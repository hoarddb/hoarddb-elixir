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

defmodule Hoarddb.Conformance.FrameTest do
  @moduledoc """
  The frame rows of `driver-vectors/v1.json` and the bounds of the two wire forms
  they rest on: the frame and the uvarint.

  A frame is the version byte, the 4-byte little-endian length, the opcode, the
  16-byte request ID and the payload. The length word counts the opcode, the
  request ID and the payload, so a frame is at least 17 and at most 32 MiB, and it
  is judged from the first five bytes so a lying length never allocates a body. A
  uvarint is the length form the ring's records write: seven bits a byte, low
  first, the high bit set while more bytes follow, and only ever the shortest form.

  Every frame row replayed here is registered as run with
  `Hoarddb.Conformance.Held` against the rows `Hoarddb.Conformance.Corpus`
  enumerates, so a frame row the corpus gains is a row this file has not replayed
  and the run says so.

  Tagged `:frame`, which is the step's check (`mix test --only frame`).
  """

  use ExUnit.Case, async: true

  @moduletag :frame

  alias Hoarddb.Conformance.Corpus
  alias Hoarddb.Conformance.Held
  alias Hoarddb.Conformance.Hex
  alias Hoarddb.Conformance.Testdata
  alias Hoarddb.Wire.Constants
  alias Hoarddb.Wire.Frame
  alias Hoarddb.Wire.Uvarint

  @vectors "driver-vectors/v1.json"
  @frame_rows 7

  # The shortest form of each number, as the wire writes it, plus the two ends of
  # the ten-byte width: 2^63 and 2^64-1.
  @uvarint_encodings [
    {0, "00"},
    {1, "01"},
    {127, "7f"},
    {128, "8001"},
    {300, "ac02"},
    {16_383, "ff7f"},
    {16_384, "808001"},
    {4_294_967_295, "ffffffff0f"},
    {72_057_594_037_927_935, "ffffffffffffff7f"},
    {9_223_372_036_854_775_808, "80808080808080808001"},
    {18_446_744_073_709_551_615, "ffffffffffffffffff01"}
  ]

  # Every way a uvarint stops being a canonical number: cut off, not the shortest
  # form, past 64 bits, and longer than ten bytes.
  @uvarint_refusals [
    {"", :cut_off},
    {"80", :cut_off},
    {"ff80", :cut_off},
    {"8000", :not_shortest},
    {"8100", :not_shortest},
    {"ffffffffffffffffff00", :not_shortest},
    {"ffffffffffffffffff02", :past_64_bits},
    {"ffffffffffffffffff7f", :past_64_bits},
    {"80808080808080808080", :too_long},
    {"ffffffffffffffffffff01", :too_long}
  ]

  test "FrameRowsMatchTheCorpus" do
    rows = frame_rows()

    assert length(rows) == @frame_rows,
           "driver-vectors/v1.json carries #{length(rows)} frame rows where the corpus has " <>
             "#{@frame_rows}. Fix: replay every frame row the file carries."

    register_frame_rows(rows, "FrameRowsMatchTheCorpus")

    counts =
      Enum.reduce(rows, %{accepted: 0, refused: 0}, fn row, counts ->
        Map.update!(counts, check_frame_row(row), &(&1 + 1))
      end)

    assert counts.accepted == 3,
           "the corpus accepts #{counts.accepted} of its frame rows where three are accepted " <>
             "(the empty payload, the BSON payload and the zero request ID)."

    assert counts.refused == 4,
           "the corpus refuses #{counts.refused} of its frame rows where four are refused " <>
             "(a short length, an oversize length, a bad version and a truncated body)."
  end

  # The length word is judged from the five-byte prefix before any body is read: a
  # frame of exactly the 32 MiB cap writes and reads back, and one byte past it is
  # refused. A `>=` where `>` belongs passes the second assertion and fails the
  # first.
  test "TheLengthBoundIsInclusiveAtTheCap" do
    max_length = Frame.max_length()
    payload = :binary.copy(<<0>>, max_length - Frame.min_length())
    request_id = :binary.copy(<<0>>, Frame.request_id_length())
    opcode = Constants.opcodes()["OpRingReply"]

    largest = Frame.new(opcode, request_id, payload)

    assert largest.length == max_length,
           "a frame carrying #{byte_size(payload)} payload bytes has length " <>
             "#{largest.length}, not #{max_length}."

    encoded = Frame.encode(largest)

    assert byte_size(encoded) == Frame.header_size() + byte_size(payload),
           "the largest legal frame encodes to #{byte_size(encoded)} bytes where the header " <>
             "and the payload are #{Frame.header_size() + byte_size(payload)}."

    decoded = Frame.decode(encoded)

    assert decoded.length == max_length,
           "the largest legal frame decodes to length #{decoded.length}, not #{max_length}."

    assert byte_size(decoded.payload) == byte_size(payload),
           "the largest legal frame decodes to a payload of #{byte_size(decoded.payload)} bytes " <>
             "where #{byte_size(payload)} were sent."

    over = Frame.new(opcode, request_id, :binary.copy(<<0>>, byte_size(payload) + 1))
    refusal = assert_raise Frame.Refusal, fn -> Frame.encode(over) end

    assert refusal.refusal == :length_too_large,
           "a frame one byte over the cap is refused for #{inspect(refusal.refusal)}, not " <>
             ":length_too_large."
  end

  # A request ID is 16 bytes on the wire; a caller that builds one of another width
  # has a bug the encoder names instead of writing a frame no peer can match.
  test "ARequestIdIsSixteenBytes" do
    refusal =
      assert_raise ArgumentError, fn ->
        Frame.new(Constants.opcodes()["OpRingReply"], :binary.copy(<<0>>, 15), <<>>)
      end

    assert refusal.message =~ "16",
           "the message does not name the 16-byte width: #{inspect(refusal.message)}."
  end

  # Before the first byte of the five-byte prefix counts: a frame too short to hold
  # the prefix is reported as truncated, not read as a length from bytes that are not
  # there.
  test "APrefixShorterThanFiveBytesIsTruncated" do
    refusal = assert_raise Frame.Refusal, fn -> Frame.decode(Hex.to_bytes("01000000")) end

    assert refusal.refusal == :truncated,
           "a four-byte prefix is refused for #{inspect(refusal.refusal)}, not :truncated."
  end

  test "UvarintsEncodeToTheirShortestForm" do
    widest = Hex.to_bytes("ffffffffffffffffff01")

    assert Uvarint.max_width() == byte_size(widest),
           "Uvarint.max_width/0 is #{Uvarint.max_width()} where the widest 64-bit number takes " <>
             "#{byte_size(widest)} bytes."

    for {value, hex} <- @uvarint_encodings do
      encoded = Uvarint.encode(value)

      assert Hex.from_bytes(encoded) == hex,
             "#{value} encodes to #{inspect(Hex.from_bytes(encoded))} where it is #{inspect(hex)}. " <>
               "Fix: write seven bits a byte, low first, with the high bit set while more follow."

      assert Uvarint.read(encoded) == {value, byte_size(encoded)},
             "#{hex} does not read back as #{value} in #{byte_size(encoded)} bytes: " <>
               "#{inspect(Uvarint.read(encoded))}."
    end
  end

  # Seven bits a byte, low first: the reader stops at the first byte without the high
  # bit and leaves the rest of the buffer alone.
  test "AReaderStopsAtTheTerminator" do
    bytes = Hex.to_bytes("ac027f")

    assert Uvarint.read(bytes) == {300, 2},
           "ac027f reads as #{inspect(Uvarint.read(bytes))}, not 300 in 2 bytes."

    assert Uvarint.read(binary_part(bytes, 2, 1)) == {127, 1},
           "the byte after the terminator reads as " <>
             "#{inspect(Uvarint.read(binary_part(bytes, 2, 1)))}, not 127 in 1 byte."
  end

  test "UvarintsRefuseBytesThatAreNotACanonicalNumber" do
    for {hex, expected} <- @uvarint_refusals do
      refusal = assert_raise Uvarint.Refusal, fn -> Uvarint.read(Hex.to_bytes(hex)) end

      assert refusal.refusal == expected,
             "#{inspect(hex)} is refused for #{inspect(refusal.refusal)} where it is " <>
               "#{inspect(expected)}."

      assert is_binary(refusal.message) and String.trim(refusal.message) != "",
             "#{inspect(hex)}: the refusal message is empty."
    end
  end

  # Every frame row the file carries, and nothing else.
  defp frame_rows do
    @vectors
    |> Testdata.load()
    |> Map.fetch!("vectors")
    |> Enum.filter(&(&1["kind"] == "frame"))
  end

  defp check_frame_row(row) do
    name = Map.fetch!(row, "name")
    bytes = Hex.to_bytes(Map.fetch!(row, "frame_hex"))
    expect = Map.fetch!(row, "expect")

    case Map.fetch!(expect, "result") do
      "accept" ->
        frame = Frame.decode(bytes)

        assert Frame.protocol_version() == Map.fetch!(expect, "version"),
               "#{name}: the driver writes version #{Frame.protocol_version()} where the corpus " <>
                 "writes #{inspect(Map.fetch!(expect, "version"))}; version 1 is the only one."

        assert frame.length == Map.fetch!(expect, "length"),
               "#{name}: the frame is #{frame.length} bytes long where the corpus writes " <>
                 "#{Map.fetch!(expect, "length")}. Fix: count the opcode, the request ID and the " <>
                 "payload in the length word, and nothing else."

        assert frame.opcode == Map.fetch!(expect, "opcode"),
               "#{name}: the opcode is #{frame.opcode} where the corpus writes " <>
                 "#{Map.fetch!(expect, "opcode")}."

        assert Hex.from_bytes(frame.request_id) == Map.fetch!(expect, "request_id_hex"),
               "#{name}: the request ID reads as #{Hex.from_bytes(frame.request_id)} where the " <>
                 "corpus writes #{Map.fetch!(expect, "request_id_hex")}."

        payload_hex = Map.get(expect, "payload_hex", "")

        assert Hex.from_bytes(frame.payload) == payload_hex,
               "#{name}: the payload reads as #{Hex.from_bytes(frame.payload)} where the corpus " <>
                 "writes #{inspect(payload_hex)}."

        assert Hex.from_bytes(Frame.encode(frame)) == Map.fetch!(row, "frame_hex"),
               "#{name}: the frame re-encodes to #{Hex.from_bytes(Frame.encode(frame))} where the " <>
                 "corpus writes #{Map.fetch!(row, "frame_hex")}."

        :accepted

      "refuse" ->
        expected = frame_refusal(Map.fetch!(expect, "refuse_because"))
        refusal = assert_raise Frame.Refusal, fn -> Frame.decode(bytes) end

        assert refusal.refusal == expected,
               "#{name}: the frame is refused for #{inspect(refusal.refusal)} where the corpus " <>
                 "says #{inspect(expected)}."

        assert is_binary(refusal.message) and String.trim(refusal.message) != "",
               "#{name}: the refusal message is empty."

        :refused
    end
  end

  # The rule the corpus names, as the driver spells it.
  defp frame_refusal("length-too-small"), do: :length_too_small
  defp frame_refusal("length-too-large"), do: :length_too_large
  defp frame_refusal("bad-version"), do: :bad_version
  defp frame_refusal("truncated"), do: :truncated

  defp frame_refusal(name) do
    raise ArgumentError,
          "The corpus refuses a frame because #{inspect(name)}, which this test does not know. " <>
            "Fix: add the rule to Hoarddb.Wire.Frame.Refusal and read it here."
  end

  # Registers each replayed row as run by the test that replays it, and holds the
  # registry to the catalogue's frame rows: the two must name the same rows, so a row
  # added to the file fails here instead of passing unseen.
  defp register_frame_rows(rows, test_name) do
    keys = Enum.map(rows, &"#{@vectors}:#{Map.fetch!(&1, "name")}")

    catalogue =
      Corpus.rows()
      |> Enum.filter(&(&1.file == @vectors and String.starts_with?(&1.name, "frame")))
      |> Enum.map(& &1.key)

    assert Enum.sort(catalogue) == Enum.sort(keys),
           "the catalogue lists #{length(catalogue)} frame rows of #{@vectors} and this test " <>
             "replays #{length(keys)}. Fix: enumerate every frame row in " <>
             "Hoarddb.Conformance.Corpus, or replay it here."

    registry = Enum.reduce(keys, Held.new(), &Held.run(&2, &1, test_name))
    uncovered = Held.uncovered(registry, keys)

    assert uncovered == [],
           "these frame rows are neither run nor held: #{inspect(uncovered)}."
  end
end
