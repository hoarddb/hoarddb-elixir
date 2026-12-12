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

defmodule Hoarddb.Auth.Scram do
  @moduledoc """
  The scram-argon2id arithmetic and message grammar of the login: RFC 5802's SCRAM
  with Argon2id in place of PBKDF2, and two extra server-first attributes, `k`
  (memory in KiB) and `l` (lanes) (GAP-50 sections 2, 4.2 and 6.1).

  The client's half only. It writes client-first, checks server-first before it
  derives or answers, derives the keys once per session, proves them and checks
  server-final. The server's verify path is not here; what the two halves share is
  `driver-vectors/scram-argon2id.json`, and every row of it is replayed by
  `test/scram_vectors_test.exs`.
  """

  alias Hoarddb.Auth.Argon2id

  defmodule Parameters do
    @moduledoc "The Argon2id work factors of one credential, as the server-first names them."

    @enforce_keys [:iterations, :memory_kib, :parallelism]
    defstruct [:iterations, :memory_kib, :parallelism]

    @type t :: %__MODULE__{
            iterations: pos_integer(),
            memory_kib: pos_integer(),
            parallelism: pos_integer()
          }
  end

  defmodule Keys do
    @moduledoc "The keys one derivation yields (GAP-50 section 2)."

    @enforce_keys [:salted_password, :client_key, :stored_key, :server_key]
    defstruct [:salted_password, :client_key, :stored_key, :server_key]

    @type t :: %__MODULE__{
            salted_password: binary(),
            client_key: binary(),
            stored_key: binary(),
            server_key: binary()
          }
  end

  defmodule ServerFirst do
    @moduledoc "A server-first message that passed every client-side check."

    @enforce_keys [:combined_nonce, :salt, :parameters]
    defstruct [:combined_nonce, :salt, :parameters]

    @type t :: %__MODULE__{
            combined_nonce: String.t(),
            salt: binary(),
            parameters: Parameters.t()
          }
  end

  # The credential window of GAP-50 section 6.1, a client refusing to allocate
  # gigabytes or spin for minutes because a node said so. The twelve window rows of
  # the corpus are these bounds and one KiB or one lane outside each of them.
  @min_memory_kib 65_536
  @max_memory_kib 131_072
  @min_iterations 3
  @max_iterations 6
  @min_parallelism 1
  @max_parallelism 16
  @min_salt_length 16
  @max_salt_length 64

  @key_length 32
  @min_server_nonce_length 24
  @max_user_bytes 1021

  @client_key_label "Client Key"
  @server_key_label "Server Key"
  @gs2_header "n,,"
  @channel_binding "c=biws"

  @doc """
  The window a client derives inside. Returns `nil` when the work factors and the
  salt are inside it, otherwise the one bound the challenge breaks, in the words the
  corpus uses so a driver and a node name the same rule.
  """
  @spec window_violation(Parameters.t(), non_neg_integer()) :: nil | String.t()
  def window_violation(%Parameters{} = parameters, salt_length) do
    cond do
      parameters.memory_kib < @min_memory_kib or parameters.memory_kib > @max_memory_kib ->
        "its memory cost is #{parameters.memory_kib} KiB and a cluster accepts " <>
          "#{@min_memory_kib} to #{@max_memory_kib} KiB"

      parameters.iterations < @min_iterations or parameters.iterations > @max_iterations ->
        "it takes #{parameters.iterations} iterations and a cluster accepts " <>
          "#{@min_iterations} to #{@max_iterations}"

      parameters.parallelism < @min_parallelism or parameters.parallelism > @max_parallelism ->
        "its parallelism is #{parameters.parallelism} and a cluster accepts " <>
          "#{@min_parallelism} to #{@max_parallelism}"

      salt_length < @min_salt_length or salt_length > @max_salt_length ->
        "its salt is #{salt_length} bytes and a cluster accepts " <>
          "#{@min_salt_length} to #{@max_salt_length}"

      true ->
        nil
    end
  end

  @doc """
  Derives one credential's keys: Argon2id at the challenge's work factors, then the
  two HMACs and the one SHA-256 of GAP-50 section 2.
  """
  @spec derive(binary(), binary(), Parameters.t()) :: {:ok, Keys.t()} | {:error, String.t()}
  def derive(password, salt, %Parameters{} = parameters) do
    with {:ok, salted_password} <-
           Argon2id.derive(
             password,
             salt,
             parameters.iterations,
             parameters.memory_kib,
             parameters.parallelism,
             @key_length
           ) do
      {:ok, keys_from_salted_password(salted_password)}
    end
  end

  @doc """
  The keys that follow a SaltedPassword. RFC 7677's vector enters here with
  PBKDF2-SHA-256's output standing in for Argon2id's, which is what checks the
  arithmetic apart from the derivation.
  """
  @spec keys_from_salted_password(binary()) :: Keys.t()
  def keys_from_salted_password(salted_password) do
    client_key = hmac(salted_password, @client_key_label)

    %Keys{
      salted_password: salted_password,
      client_key: client_key,
      stored_key: :crypto.hash(:sha256, client_key),
      server_key: hmac(salted_password, @server_key_label)
    }
  end

  @doc """
  The user name as RFC 5802 spells it: `=` as `=3D` and `,` as `=2C`, upper-case hex
  only, so decoding and re-encoding are the identity and a re-encoded AuthMessage
  cannot pass unnoticed. The name is 1 to #{@max_user_bytes} bytes of UTF-8 with no
  control character, which is the text the node's own account check takes.
  """
  @spec sasl_name(binary()) :: {:ok, String.t()} | {:error, String.t()}
  def sasl_name(user) do
    cond do
      byte_size(user) == 0 or byte_size(user) > @max_user_bytes ->
        {:error,
         "The user name is #{byte_size(user)} bytes and a login name is 1 to " <>
           "#{@max_user_bytes} bytes of UTF-8. Fix: pass the name the account was created " <>
           "with."}

      not String.valid?(user) ->
        {:error,
         "The user name is not valid UTF-8. Fix: pass the name the account was created " <>
           "with, as UTF-8 text."}

      Regex.match?(~r/\p{Cc}/u, user) ->
        {:error,
         "The user name holds a control character, which no account name may. Fix: pass " <>
           "the name the account was created with."}

      true ->
        {:ok, user |> String.replace("=", "=3D") |> String.replace(",", "=2C")}
    end
  end

  @doc """
  Client-first-bare: the part of the first message AuthMessage holds, `n=` the user
  name and `r=` this client's own nonce.
  """
  @spec client_first_bare(binary(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def client_first_bare(user, client_nonce) do
    with {:ok, name} <- sasl_name(user) do
      {:ok, "n=#{name},r=#{client_nonce}"}
    end
  end

  @doc """
  The login's first message: the GS2 header `n,,` (no channel binding, no authzid),
  then client-first-bare.
  """
  @spec client_first(binary(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def client_first(user, client_nonce) do
    with {:ok, bare} <- client_first_bare(user, client_nonce) do
      {:ok, @gs2_header <> bare}
    end
  end

  @doc """
  Checks a server-first message before the client derives or answers: attributes
  exactly `r`, `s`, `i`, `k`, `l` in that order, a combined nonce that starts with
  this client's nonce and adds a server nonce of at least #{@min_server_nonce_length}
  printable characters, a canonical base64 salt, and work factors inside the window.

  Returns the nonce, salt and work factors, or the one rule the message breaks. A
  challenge that names a foreign nonce prefix is how a hostile or confused node
  makes a client prove itself to the wrong exchange, so nothing is derived on it.
  """
  @spec parse_server_first(binary(), String.t()) :: {:ok, ServerFirst.t()} | {:error, String.t()}
  def parse_server_first(server_first, client_nonce) do
    with {:ok, [nonce, salt, iterations, memory_kib, lanes]} <- attributes(server_first),
         {:ok, combined_nonce} <- combined_nonce(nonce, client_nonce),
         {:ok, salt} <- canonical_base64(salt, "the salt"),
         {:ok, parameters} <- parameters(iterations, memory_kib, lanes),
         :ok <- inside_window(parameters, byte_size(salt)) do
      {:ok, %ServerFirst{combined_nonce: combined_nonce, salt: salt, parameters: parameters}}
    end
  end

  @doc """
  AuthMessage: client-first-bare, server-first and the client-final without its
  proof, comma-joined. The server's own bytes go in unchanged, never re-encoded, so
  both sides sign one exchange.
  """
  @spec auth_message(String.t(), String.t(), String.t()) :: String.t()
  def auth_message(client_first_bare, server_first, combined_nonce) do
    "#{client_first_bare},#{server_first},#{@channel_binding},r=#{combined_nonce}"
  end

  @doc """
  ClientProof: ClientKey XOR HMAC-SHA256(StoredKey, AuthMessage). The signature is
  keyed with StoredKey and only the XOR is over ClientKey; the server checks it by
  XORing the proof with its own signature and hashing the result to StoredKey, so
  no stored value is itself a way in.
  """
  @spec client_proof(binary(), binary(), String.t()) :: binary()
  def client_proof(client_key, stored_key, auth_message) do
    xor(client_key, hmac(stored_key, auth_message))
  end

  @doc "The client-final message: `c=biws`, the combined nonce, and the proof in base64."
  @spec client_final(String.t(), binary()) :: String.t()
  def client_final(combined_nonce, client_proof) do
    "#{@channel_binding},r=#{combined_nonce},p=#{Base.encode64(client_proof)}"
  end

  @doc "ServerSignature: HMAC-SHA256(ServerKey, AuthMessage)."
  @spec server_signature(binary(), String.t()) :: binary()
  def server_signature(server_key, auth_message), do: hmac(server_key, auth_message)

  @doc """
  True only for a server-final of `v=<canonical base64 of #{@key_length} bytes>`
  equal to the signature this client computes over this exchange, compared in
  constant time with `:crypto.hash_equals/2` so the comparison cannot be timed byte
  by byte. Anything else, including a server error attribute, is false: the client
  verifies server-final before it adopts any field of the server's reply.
  """
  @spec check_server_final(binary(), binary(), String.t()) :: boolean()
  def check_server_final(server_final, server_key, auth_message) do
    with "v=" <> encoded <- server_final,
         {:ok, received} when byte_size(received) == @key_length <-
           canonical_base64(encoded, "the server signature") do
      :crypto.hash_equals(received, server_signature(server_key, auth_message))
    else
      _ -> false
    end
  end

  @doc """
  The mask the server XORs over a stored key: HMAC-SHA256(pepper key,
  `label || 0x00 || mask_nonce || salt`) (GAP-50 section 3.2).

  The driver never masks anything; this is here because the corpus pins the
  function the server runs, and the three implementations of one login must not
  drift apart silently.
  """
  @spec mask(String.t(), binary(), binary(), binary()) :: binary()
  def mask(label, pepper_key, mask_nonce, salt) do
    hmac(pepper_key, label <> <<0>> <> mask_nonce <> salt)
  end

  @doc "The byte-wise XOR of two equal-length keys or digests."
  @spec xor(binary(), binary()) :: binary()
  def xor(left, right), do: :crypto.exor(left, right)

  defp attributes(server_first) do
    case String.split(server_first, ",") do
      ["r=" <> nonce, "s=" <> salt, "i=" <> iterations, "k=" <> memory_kib, "l=" <> lanes] ->
        {:ok, [nonce, salt, iterations, memory_kib, lanes]}

      _ ->
        {:error,
         refused("the server-first message must hold exactly r, s, i, k, l in that order")}
    end
  end

  defp combined_nonce(combined_nonce, client_nonce) do
    cond do
      not String.starts_with?(combined_nonce, client_nonce) ->
        {:error, refused("the server's nonce does not start with the one this client sent")}

      byte_size(combined_nonce) - byte_size(client_nonce) < @min_server_nonce_length ->
        {:error,
         refused("the server added fewer than #{@min_server_nonce_length} nonce characters")}

      not printable_ascii?(combined_nonce) ->
        {:error, refused("the server's nonce holds a character that is not printable ASCII")}

      true ->
        {:ok, combined_nonce}
    end
  end

  # RFC 5802 requires a printable US-ASCII nonce, and one value with one text keeps
  # the nonce out of AuthMessage's encoding.
  defp printable_ascii?(text) do
    Enum.all?(:binary.bin_to_list(text), &(&1 >= ?! and &1 <= ?~))
  end

  # One value has one text: a decoder that tolerated whitespace or a missing padding
  # would let two texts mean the same salt, so a decode is accepted only when it
  # re-encodes to the bytes that arrived.
  defp canonical_base64(text, what) do
    with {:ok, bytes} <- Base.decode64(text) do
      if Base.encode64(bytes) == text do
        {:ok, bytes}
      else
        {:error, refused("#{what} is not canonical base64")}
      end
    else
      :error -> {:error, refused("#{what} is not canonical base64")}
    end
  end

  defp parameters(iterations, memory_kib, lanes) do
    with {:ok, iterations} <- count(iterations, "i"),
         {:ok, memory_kib} <- count(memory_kib, "k"),
         {:ok, parallelism} <- count(lanes, "l") do
      {:ok, %Parameters{iterations: iterations, memory_kib: memory_kib, parallelism: parallelism}}
    end
  end

  defp count(text, attribute) do
    if Regex.match?(~r/\A(?:0|[1-9][0-9]{0,8})\z/, text) do
      {:ok, String.to_integer(text)}
    else
      {:error, refused("attribute #{attribute} is not a plain decimal number")}
    end
  end

  defp inside_window(parameters, salt_length) do
    case window_violation(parameters, salt_length) do
      nil ->
        :ok

      violation ->
        {:error,
         refused("the server asked for a derivation outside the accepted window: #{violation}")}
    end
  end

  defp hmac(key, text), do: :crypto.mac(:hmac, :sha256, key, text)

  defp refused(rule) do
    "The login exchange was refused by this client: #{rule}. Fix: connect to a hoardDB node " <>
      "of this version; a server that answers like this is not one."
  end
end
