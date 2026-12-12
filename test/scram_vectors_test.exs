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

defmodule Hoarddb.Conformance.ScramVectorsTest do
  @moduledoc """
  The login arithmetic against known answers: RFC 7677's SCRAM vector, the three
  hoardDB exchanges and the twelve window rows of `driver-vectors/scram-argon2id.json`,
  and the checks the client makes before it derives or answers.

  Tagged `:scram`, which is the step's check (`mix test --only scram`).
  """

  use ExUnit.Case, async: true

  @moduletag :scram

  alias Hoarddb.Auth.Argon2id
  alias Hoarddb.Auth.Scram
  alias Hoarddb.Auth.Scram.Parameters
  alias Hoarddb.Conformance.Corpus
  alias Hoarddb.Conformance.Held
  alias Hoarddb.Conformance.Hex
  alias Hoarddb.Conformance.Testdata

  @vector_file "driver-vectors/scram-argon2id.json"

  @client_nonce "AAECAwQFBgcICQoLDA0ODxAREhMUFRYX"
  @server_nonce "ICEiIyQlJicoKSorLC0uLzAxMjM0NTY3"
  @salt "AQIDBAUGBwgJCgsMDQ4PEA=="
  @rfc7677_nonce "rOprNGfwEbeRWgbNEkqO"

  test "Rfc7677Arithmetic" do
    vector = document()["rfc7677"]
    client_first_bare = vector["client_first_bare"]
    auth_message = vector["auth_message"]
    [auth_prefix, combined_nonce] = String.split(auth_message, ",c=biws,r=")

    assert auth_prefix == client_first_bare <> "," <> vector["server_first"],
           "the RFC 7677 AuthMessage is not client-first-bare, server-first and the client-final prefix"

    salted_password =
      :crypto.pbkdf2_hmac(
        :sha256,
        vector["password"],
        base64(vector["salt"]),
        vector["pbkdf2_iterations"],
        32
      )

    keys = Scram.keys_from_salted_password(salted_password)
    proof = Scram.client_proof(keys.client_key, keys.stored_key, auth_message)
    signature = Scram.server_signature(keys.server_key, auth_message)

    assert Scram.client_first_bare(vector["username"], @rfc7677_nonce) ==
             {:ok, client_first_bare},
           "client-first-bare is not n=<saslname>,r=<c-nonce>"

    assert Scram.auth_message(client_first_bare, vector["server_first"], combined_nonce) ==
             auth_message,
           "AuthMessage is not client-first-bare, server-first and c=biws,r=<nonce>"

    assert Hex.from_bytes(keys.salted_password) == vector["salted_password"]
    assert Hex.from_bytes(keys.client_key) == vector["client_key"]
    assert Hex.from_bytes(keys.stored_key) == vector["stored_key"]
    assert Hex.from_bytes(keys.server_key) == vector["server_key"]
    assert Base.encode64(proof) == vector["client_proof"]
    assert Scram.client_final(combined_nonce, proof) == vector["client_final"]
    assert Base.encode64(signature) == vector["server_signature"]
    assert "v=" <> Base.encode64(signature) == vector["server_final"]

    assert Scram.check_server_final(vector["server_final"], keys.server_key, auth_message),
           "the RFC 7677 server-final should check against its ServerKey and AuthMessage"
  end

  # Known answers computed by the server's own Argon2id (golang.org/x/crypto/argon2),
  # which shares no code with the NIF the driver calls, at work factors that are not the
  # corpus's defaults: a hard-coded 64 MiB, 3 passes, 4 lanes fails both rows. The first
  # row is RFC 9106 section 5.3's password, salt, passes, memory and lanes; that vector
  # also sets an 8-byte secret and 12-byte associated data, which argon2_elixir 5.0.0
  # cannot pass (c_src/argon2_nif.c sets both to NULL), so its published tag is out of
  # this NIF's reach and these two rows are what pin the wrapper's argument order.
  test "Argon2idTakesItsWorkFactorsFromTheCredential" do
    assert {:ok, tag} =
             Argon2id.derive(:binary.copy(<<1>>, 32), :binary.copy(<<2>>, 16), 3, 32, 4, 32)

    assert Hex.from_bytes(tag) ==
             "03aab965c12001c9d7d0d2de33192c0494b684bb148196d73c1df1acaf6d0c2e",
           "Argon2id at RFC 9106's parameters is not the known answer"

    assert {:ok, tag} =
             Argon2id.derive("credential work factors", :binary.copy(<<7>>, 16), 6, 128, 16, 32)

    assert Hex.from_bytes(tag) ==
             "7b0c4b6f1e62e28cadf721fe7fab85c53f68669acb73daa1b45433c9d8f1bf4f",
           "Argon2id at 6 passes, 128 KiB and 16 lanes is not the known answer"
  end

  test "Argon2idRefusesAMemoryCostItsLibraryCannotExpress" do
    assert {:error, message} =
             Argon2id.derive("pw", :binary.copy(<<0>>, 16), 3, 100_000, 4, 32)

    assert message =~ "100000", "the refusal does not name the memory cost it was given"
    assert message =~ "power of two", "the refusal does not say what the library needs"
    assert message =~ "auth.argon2_memory", "the refusal does not name the fix"
  end

  test "ExchangeRowsMatch" do
    document = document()
    labels = document["labels"]
    exchanges = document["exchanges"]

    assert length(exchanges) == 3,
           "the corpus holds #{length(exchanges)} exchanges, not the three this test replays"

    for exchange <- exchanges do
      name = exchange["name"]
      client_nonce = exchange["client_nonce"]

      assert Scram.client_first(exchange["username"], client_nonce) ==
               {:ok, exchange["client_first"]},
             "#{name}: client-first is not n,,n=<saslname>,r=<c-nonce>"

      "n,," <> client_first_bare = exchange["client_first"]

      assert {:ok, server_first} =
               Scram.parse_server_first(exchange["server_first"], client_nonce)

      assert server_first.combined_nonce == client_nonce <> exchange["server_nonce"],
             "#{name}: the combined nonce is not the client nonce then the server nonce"

      assert server_first.salt == base64(exchange["salt"]), "#{name}: the salt was not decoded"

      assert server_first.parameters == parameters_of(exchange),
             "#{name}: the work factors are not the ones the challenge names"

      auth_message =
        Scram.auth_message(
          client_first_bare,
          exchange["server_first"],
          server_first.combined_nonce
        )

      assert auth_message == exchange["auth_message"],
             "#{name}: AuthMessage does not use the bytes the server sent"

      assert {:ok, keys} =
               Scram.derive(exchange["password"], server_first.salt, server_first.parameters)

      assert Hex.from_bytes(keys.salted_password) == exchange["salted_password"], name
      assert Hex.from_bytes(keys.client_key) == exchange["client_key"], name
      assert Hex.from_bytes(keys.stored_key) == exchange["stored_key"], name
      assert Hex.from_bytes(keys.server_key) == exchange["server_key"], name

      proof = Scram.client_proof(keys.client_key, keys.stored_key, auth_message)

      assert Base.encode64(proof) == exchange["client_proof"],
             "#{name}: ClientProof is not ClientKey XOR HMAC-SHA256(StoredKey, AuthMessage)"

      assert Scram.client_final(server_first.combined_nonce, proof) == exchange["client_final"],
             "#{name}: client-final is not c=biws,r=<nonce>,p=<proof>"

      assert Base.encode64(Scram.server_signature(keys.server_key, auth_message)) ==
               exchange["server_signature"],
             "#{name}: ServerSignature is not HMAC-SHA256(ServerKey, AuthMessage)"

      assert Scram.check_server_final(exchange["server_final"], keys.server_key, auth_message),
             "#{name}: the corpus server-final should check"

      mask_stored =
        Scram.mask(
          labels["mask_stored_key"],
          hex(exchange["pepper_key"]),
          hex(exchange["mask_nonce"]),
          server_first.salt
        )

      mask_server =
        Scram.mask(
          labels["mask_server_key"],
          hex(exchange["pepper_key"]),
          hex(exchange["mask_nonce"]),
          server_first.salt
        )

      assert Hex.from_bytes(mask_stored) == exchange["mask_stored_key"],
             "#{name}: the stored-key mask is not HMAC-SHA256(K, label || 0x00 || nonce || salt)"

      assert Hex.from_bytes(mask_server) == exchange["mask_server_key"],
             "#{name}: the server-key mask is not HMAC-SHA256(K, label || 0x00 || nonce || salt)"

      assert Hex.from_bytes(Scram.xor(keys.stored_key, mask_stored)) ==
               exchange["masked_stored_key"],
             "#{name}: the masked stored key is not the key XOR its mask"

      assert Hex.from_bytes(Scram.xor(keys.server_key, mask_server)) ==
               exchange["masked_server_key"],
             "#{name}: the masked server key is not the key XOR its mask"
    end
  end

  test "WindowRowsAreAcceptedOrRefused" do
    windows = document()["window"]

    assert length(windows) == 12,
           "the corpus holds #{length(windows)} window rows, not the twelve this test replays"

    for row <- windows do
      violation = Scram.window_violation(parameters_of(row), row["salt_len"])

      assert is_nil(violation) == row["accepted"],
             "#{row["name"]}: the client's window disagrees with the corpus about this parameter set"

      if violation != nil do
        assert violation == row["refused_because"],
               "#{row["name"]}: the refusal text is #{inspect(violation)}"
      end
    end
  end

  test "ServerFirstThatBreaksARuleIsRefusedBeforeDeriving" do
    assert {:ok, parsed} = Scram.parse_server_first(server_first_text(), @client_nonce)

    assert parsed.combined_nonce == @client_nonce <> @server_nonce,
           "a well-formed server-first was not parsed to its combined nonce"

    assert parsed.parameters == %Parameters{iterations: 3, memory_kib: 65_536, parallelism: 4}

    for {rule, server_first, fragment} <- refused_server_firsts() do
      assert {:error, message} = Scram.parse_server_first(server_first, @client_nonce), rule

      assert message =~ fragment,
             "#{rule}: the refusal does not name the rule: #{inspect(message)}"
    end
  end

  test "SaslNameEscapesCommaAndEqualsInUpperCaseHex" do
    assert Scram.sasl_name("ops,team=blue") == {:ok, "ops=2Cteam=3Dblue"}
    assert Scram.sasl_name("ada") == {:ok, "ada"}

    assert Scram.client_first("ada", @client_nonce) ==
             {:ok, "n,,n=ada,r=" <> @client_nonce},
           "client-first is not the GS2 header n,, then client-first-bare"

    for {rule, name, fragment} <- refused_user_names() do
      assert {:error, message} = Scram.sasl_name(name), rule

      assert message =~ fragment,
             "#{rule}: the refusal does not name the rule: #{inspect(message)}"
    end
  end

  test "ServerFinalThatDoesNotCheckIsRefused" do
    keys = Scram.keys_from_salted_password(:binary.copy(<<7>>, 32))
    auth_message = "n=ada,r=x,r=xy,s=AA==,i=3,k=65536,l=4,c=biws,r=xy"
    good = "v=" <> Base.encode64(Scram.server_signature(keys.server_key, auth_message))

    assert Scram.check_server_final(good, keys.server_key, auth_message)

    refute Scram.check_server_final(
             "v=" <> Base.encode64(:binary.copy(<<0>>, 32)),
             keys.server_key,
             auth_message
           )

    refute Scram.check_server_final(good, keys.server_key, auth_message <> ",x=y")
    refute Scram.check_server_final("v=", keys.server_key, auth_message)
    refute Scram.check_server_final("not base64", keys.server_key, auth_message)
    refute Scram.check_server_final("v=not base64", keys.server_key, auth_message)

    refute Scram.check_server_final(
             "v=" <> Base.encode64(:binary.copy(<<0>>, 31)),
             keys.server_key,
             auth_message
           )

    refute Scram.check_server_final("e=invalid-proof", keys.server_key, auth_message)
  end

  test "EveryScramRowIsRun" do
    rows = scram_rows()

    assert length(rows) == 16,
           "the corpus holds #{length(rows)} scram rows, not one rfc7677 row, three exchanges and twelve windows"

    assert Enum.count(rows, &(&1.name == "rfc7677")) == 1
    assert Enum.count(rows, &String.starts_with?(&1.name, "exchange/")) == 3
    assert Enum.count(rows, &String.starts_with?(&1.name, "window/")) == 12

    held =
      Enum.reduce(rows, Held.new(), fn row, held -> Held.run(held, row.key, run_by(row.name)) end)

    assert Held.uncovered(held, Enum.map(rows, & &1.key)) == [],
           "a scram row is neither run by a test nor held by a rule"

    assert Held.rules(held) == [], "a scram row is held, and every one of them is replayed"
  end

  defp scram_rows, do: Enum.filter(Corpus.rows(), &(&1.file == @vector_file))

  defp run_by("rfc7677"), do: "ScramVectors.Rfc7677Arithmetic"
  defp run_by("exchange/" <> _name), do: "ScramVectors.ExchangeRowsMatch"
  defp run_by("window/" <> _name), do: "ScramVectors.WindowRowsAreAcceptedOrRefused"

  defp run_by(name) do
    raise ArgumentError,
          "scram row #{inspect(name)} has no test. Fix: add a test that replays it."
  end

  defp document, do: Testdata.load(@vector_file)

  defp hex(text), do: Hex.to_bytes(text)

  defp base64(text), do: Base.decode64!(text)

  defp parameters_of(row) do
    %Parameters{
      iterations: row["iterations"],
      memory_kib: row["memory_kib"],
      parallelism: row["parallelism"]
    }
  end

  defp server_first_text(options \\ []) do
    nonce = Keyword.get(options, :nonce, @client_nonce <> @server_nonce)
    salt = Keyword.get(options, :salt, @salt)
    tail = Keyword.get(options, :tail, ",i=3,k=65536,l=4")

    "r=#{nonce},s=#{salt}#{tail}"
  end

  defp refused_server_firsts do
    short_nonce = String.slice(@server_nonce, 0, 23)
    spaced_nonce = @client_nonce <> " " <> String.slice(@server_nonce, 1, 31)

    [
      {"a nonce that does not start with ours",
       server_first_text(nonce: "BBECAwQFBgcICQoLDA0ODxAREhMUFRYX" <> @server_nonce),
       "does not start with the one this client sent"},
      {"no server nonce", server_first_text(nonce: @client_nonce),
       "fewer than 24 nonce characters"},
      {"a server nonce one character short",
       server_first_text(nonce: @client_nonce <> short_nonce), "fewer than 24 nonce characters"},
      {"a nonce with a space", server_first_text(nonce: spaced_nonce), "not printable ASCII"},
      {"attributes out of order", "s=#{@salt},r=#{@client_nonce}#{@server_nonce},i=3,k=65536,l=4",
       "exactly r, s, i, k, l in that order"},
      {"an extension attribute", server_first_text(tail: ",i=3,k=65536,l=4,x=1"),
       "exactly r, s, i, k, l in that order"},
      {"a missing lanes attribute", server_first_text(tail: ",i=3,k=65536"),
       "exactly r, s, i, k, l in that order"},
      {"a non-canonical salt", server_first_text(salt: "AQIDBAUGBwgJCgsMDQ4PEB=="), "canonical"},
      {"a salt that is not base64", server_first_text(salt: "not base64!"), "canonical"},
      {"a salt of 15 bytes", server_first_text(salt: Base.encode64(:binary.copy(<<0>>, 15))),
       "accepts 16 to 64"},
      {"a salt of 65 bytes", server_first_text(salt: Base.encode64(:binary.copy(<<0>>, 65))),
       "accepts 16 to 64"},
      {"memory under the window", server_first_text(tail: ",i=3,k=65535,l=4"),
       "accepts 65536 to 131072"},
      {"memory of one gibibyte", server_first_text(tail: ",i=3,k=1048576,l=4"),
       "accepts 65536 to 131072"},
      {"two passes", server_first_text(tail: ",i=2,k=65536,l=4"), "accepts 3 to 6"},
      {"seven passes", server_first_text(tail: ",i=7,k=65536,l=4"), "accepts 3 to 6"},
      {"no lanes", server_first_text(tail: ",i=3,k=65536,l=0"), "accepts 1 to 16"},
      {"one lane over", server_first_text(tail: ",i=3,k=65536,l=17"), "accepts 1 to 16"},
      {"a signed pass count", server_first_text(tail: ",i=+3,k=65536,l=4"),
       "not a plain decimal number"},
      {"a pass count that is not a number", server_first_text(tail: ",i=three,k=65536,l=4"),
       "not a plain decimal number"}
    ]
  end

  defp refused_user_names do
    [
      {"an empty name", "", "1 to 1021 bytes"},
      {"a name of 1022 bytes", String.duplicate("a", 1022), "1 to 1021 bytes"},
      {"a newline in the name", "ada\n", "control character"},
      {"a NUL in the name", "a\0da", "control character"},
      {"a name that is not UTF-8", <<0xFF, 0xFE>>, "not valid UTF-8"}
    ]
  end
end
