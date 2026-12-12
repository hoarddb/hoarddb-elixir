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

defmodule Hoarddb.Trust.Fingerprint do
  @moduledoc """
  The one fingerprint format a hoardDB node prints at start-up and every client
  compares: `SHA256:` followed by the 64 lowercase hex characters of SHA-256 over
  the raw 32-byte ed25519 public key.

  Not over the certificate's DER, and not over the SubjectPublicKeyInfo structure
  that wraps the key: over the key bytes alone. One format exists on purpose. A
  comparison that mixed formats would fail every join, and a loose normalisation
  (suffix matching, say) would accept an unrelated key.
  """

  @public_key_size 32
  @prefix "SHA256:"
  @hex_digits @public_key_size * 2

  @doc "The size in bytes of the ed25519 public key a fingerprint is computed over."
  @spec public_key_size() :: pos_integer()
  def public_key_size, do: @public_key_size

  @doc "The prefix of the canonical form, `SHA256:`."
  @spec prefix() :: String.t()
  def prefix, do: @prefix

  @doc """
  The canonical fingerprint of the ed25519 public key `public_key`.

  `public_key` is the raw 32 key bytes: the last 32 bytes of the key's
  SubjectPublicKeyInfo, or the key the leaf certificate carries.
  """
  @spec of(binary()) :: String.t()
  def of(public_key) when is_binary(public_key) do
    case byte_size(public_key) do
      @public_key_size ->
        @prefix <> Base.encode16(:crypto.hash(:sha256, public_key), case: :lower)

      size ->
        raise ArgumentError,
              "An ed25519 public key is #{@public_key_size} bytes; this one is #{size}. " <>
                "Fix: pass the raw key bytes (the last #{@public_key_size} bytes of the key's " <>
                "SubjectPublicKeyInfo), not the certificate's DER."
    end
  end

  @doc """
  Canonicalises the fingerprint text `text`, the form a pin is compared in.

  The prefix and the hex digits are accepted in either case; the result is always
  `SHA256:` plus 64 lowercase hex characters.
  """
  @spec parse(String.t()) :: String.t()
  def parse(text) when is_binary(text) do
    trimmed = String.trim(text)

    case :binary.split(trimmed, ":") do
      [prefix, hex_part] ->
        hex_part = String.trim(hex_part)

        cond do
          ascii_downcase(prefix) != "sha256" ->
            raise ArgumentError, shape_refusal(text)

          byte_size(hex_part) != @hex_digits ->
            raise ArgumentError,
                  "Fingerprint #{inspect(text)} has #{byte_size(hex_part)} hex characters after " <>
                    "the prefix, want #{@hex_digits}. Fix: copy the whole fingerprint the server " <>
                    "printed at start-up, in the form SHA256:<64 hex characters>."

          not hex?(hex_part) ->
            raise ArgumentError,
                  "Fingerprint #{inspect(text)} has a character after \"SHA256:\" that is not " <>
                    "0-9 or a-f. Fix: copy the fingerprint the server printed at start-up, which " <>
                    "holds only hex digits after the prefix."

          true ->
            @prefix <> ascii_downcase(hex_part)
        end

      [_without_colon] ->
        raise ArgumentError, shape_refusal(text)
    end
  end

  @doc """
  Whether the pin `pin` names the key `public_key`.

  The pin is canonicalised first, and the two fingerprints are compared in
  constant time, so a caller cannot learn the expected fingerprint from how long
  a wrong one takes.
  """
  @spec matches?(String.t(), binary()) :: boolean()
  def matches?(pin, public_key) when is_binary(pin) and is_binary(public_key) do
    pinned = parse(pin)
    presented = of(public_key)
    :crypto.hash_equals(pinned, presented)
  end

  defp shape_refusal(text) do
    "Fingerprint #{inspect(text)} is not in the expected SHA256:<64 hex characters> form. " <>
      "Fix: copy the fingerprint the server printed at start-up, which begins with \"SHA256:\"."
  end

  defp hex?(binary) do
    for(<<character <- binary>>, do: hex_digit?(character)) |> Enum.all?()
  end

  defp hex_digit?(character) do
    character in ?0..?9 or character in ?a..?f or character in ?A..?F
  end

  defp ascii_downcase(binary) do
    for <<character <- binary>>, into: <<>> do
      if character in ?A..?Z, do: <<character + 32>>, else: <<character>>
    end
  end
end
