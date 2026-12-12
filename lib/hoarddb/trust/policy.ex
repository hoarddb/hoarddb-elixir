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
defmodule Hoarddb.Trust.Policy do
  @moduledoc """
  The decision whether a server's key is the intended one, made right after the
  TLS handshake and before any byte of the application is sent. The order is:
  pins first, then the known-servers file, then `insecure: true`; nothing set is
  refused. A mismatch is final: there is no prompt and no re-trust.
  """

  alias Hoarddb.Link.Error
  alias Hoarddb.Trust.Fingerprint
  alias Hoarddb.Trust.KnownServers

  @ed25519_oid {1, 3, 101, 112}

  @enforce_keys [:mode]
  defstruct [:mode]

  @type t :: %__MODULE__{
          mode: {:pins, [String.t()]} | {:known_servers, String.t()} | :insecure
        }

  @doc """
  Reads the trust options `:fingerprint`, `:fingerprints`, `:known_servers` and
  `:insecure`. A known-servers path overrides `insecure`: a file a caller named
  is a stricter ask than "anything".
  """
  @spec from_options(String.t(), keyword()) :: {:ok, t()} | {:error, Error.t()}
  def from_options(address, options) do
    with {:ok, pins} <- pins(options) do
      known_servers = Keyword.get(options, :known_servers)

      cond do
        pins != [] ->
          {:ok, %__MODULE__{mode: {:pins, pins}}}

        is_binary(known_servers) and known_servers != "" ->
          {:ok, %__MODULE__{mode: {:known_servers, known_servers}}}

        Keyword.get(options, :insecure, false) == true ->
          {:ok, %__MODULE__{mode: :insecure}}

        true ->
          {:error, no_trust(address)}
      end
    end
  end

  @doc "The text of the refusal when no trust option is set."
  @spec no_trust(String.t()) :: Error.t()
  def no_trust(address) do
    Error.new(
      :no_trust,
      "No trust option set for #{address}. Fix: set fingerprint: to the key the server " <>
        "printed at start, or known_servers: to a trust file, or insecure: true for a " <>
        "local node you can trust."
    )
  end

  @doc """
  Checks the certificate (DER) a server presented. `:ok` only when its ed25519 key
  is the intended one.
  """
  @spec verify(t(), String.t(), binary()) :: :ok | {:error, Error.t()}
  def verify(%__MODULE__{mode: mode}, address, der) do
    with {:ok, key} <- public_key(address, der) do
      check(mode, address, key, Fingerprint.of(key))
    end
  end

  defp pins(options) do
    texts =
      List.wrap(Keyword.get(options, :fingerprint)) ++ Keyword.get(options, :fingerprints, [])

    Enum.reduce_while(texts, {:ok, []}, fn text, {:ok, acc} ->
      try do
        {:cont, {:ok, acc ++ [Fingerprint.parse(text)]}}
      rescue
        error in ArgumentError ->
          {:halt,
           {:error,
            Error.new(
              :bad_option,
              "Option fingerprint: " <>
                error.message <>
                " Fix: pass the SHA256:... text the server printed at start, as `fingerprint: \"SHA256:...\"`."
            )}}
      end
    end)
  end

  defp public_key(address, der) do
    {:OTPCertificate, tbs, _, _} = :public_key.pkix_decode_cert(der, :otp)

    case elem(tbs, 7) do
      {:OTPSubjectPublicKeyInfo, {:PublicKeyAlgorithm, @ed25519_oid, _}, {:ECPoint, key}}
      when byte_size(key) == 32 ->
        {:ok, key}

      _other ->
        {:error, unsupported(address)}
    end
  rescue
    _error -> {:error, unsupported(address)}
  end

  defp unsupported(address) do
    Error.new(
      :unsupported_key,
      "The server at #{address} presented a key that is not ed25519; hoardDB servers use " <>
        "ed25519, so this may not be a hoardDB server. Fix: check the address, and that " <>
        "hoarddb-server is what listens there."
    )
  end

  defp check({:pins, pins}, address, key, presented) do
    # Every pin is compared so the time taken does not say which one matched.
    matched = pins |> Enum.map(&Fingerprint.matches?(&1, key)) |> Enum.any?()

    if matched do
      :ok
    else
      verdict =
        case pins do
          [only] ->
            "#{only} is pinned"

          many ->
            "none of the #{length(many)} pinned fingerprints is it: #{Enum.join(many, ", ")}"
        end

      {:error,
       Error.new(
         :pin_mismatch,
         "The server at #{address} presented #{presented} but #{verdict}. If the presented " <>
           "fingerprint is the one that server printed when it started (a node started on a " <>
           "fresh data directory has a new key), Fix: replace the pin with it; if not, " <>
           "something else is answering at #{address}.",
         presented
       )}
    end
  end

  defp check({:known_servers, path}, address, key, presented) do
    with {:ok, store} <- open_store(path),
         {:ok, lookup} <- store_error(KnownServers.lookup(store, address, key), path) do
      case lookup.match do
        :known ->
          :ok

        :changed ->
          {:error,
           Error.new(
             :key_changed,
             "The server at #{address} presented #{presented} but " <>
               "#{lookup.recorded_fingerprint} is recorded in #{path}. If the server was " <>
               "reinstalled and the presented fingerprint is the one it printed when it " <>
               "started, Fix: delete its line from #{path} and trust it again, or set " <>
               "fingerprint: to it; if not, something else is answering at that address.",
             presented
           )}

        :unknown ->
          # A library has no terminal to ask on, so the file is never written here.
          {:error,
           Error.new(
             :unknown_server,
             "The server at #{address} is not trusted yet: it presented #{presented} and " <>
               "none is pinned or recorded in #{path}. If that is the fingerprint the server " <>
               "printed when it started, Fix: set fingerprint: to it, or record it in #{path} " <>
               "with Hoarddb.Trust.KnownServers.trust/3.",
             presented
           )}
      end
    end
  end

  defp check(:insecure, address, _key, presented) do
    IO.puts(
      :stderr,
      "hoarddb: TLS certificate verification is off for #{address} (insecure: true); it " <>
        "presented #{presented}. Use this for local development only."
    )

    :ok
  end

  defp open_store(path), do: store_error(KnownServers.open(path), path)

  defp store_error({:ok, value}, _path), do: {:ok, value}

  defp store_error({:error, message}, path) do
    {:error,
     Error.new(
       :trust_store,
       "The known-servers file #{path} cannot be used: #{message}. Fix: repair or delete the file, or point `known_servers:` at another path."
     )}
  end
end
