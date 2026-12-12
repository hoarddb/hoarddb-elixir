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
defmodule Hoarddb.LinkTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Hoarddb.Link
  alias Hoarddb.Test.FakeNode
  alias Hoarddb.Trust.KnownServers
  alias Hoarddb.Wire.Frame

  @reply_opcode 223

  defp options(node, extra \\ []) do
    Keyword.merge(
      [
        address: node.address,
        user: "ada",
        password: "correct horse battery",
        fingerprint: node.fingerprint,
        request_timeout: 5_000
      ],
      extra
    )
  end

  defp request(id_byte, payload \\ "ping") do
    id = :binary.copy(<<id_byte>>, 16)
    {id, Frame.encode(Frame.new(220, id, payload))}
  end

  defp echo_script(password \\ "correct horse battery") do
    fn socket ->
      case FakeNode.login(socket, "ada", password) do
        :ok ->
          {:ok, frame} = FakeNode.read_frame(socket)
          FakeNode.send_frame(socket, @reply_opcode, frame.request_id, "echo:" <> frame.payload)
          FakeNode.read_frame(socket, 2_000)

        :rejected ->
          :ok
      end
    end
  end

  test "logs in and answers a request by its id" do
    node = FakeNode.start(echo_script())
    assert {:ok, link} = Link.start_link(options(node))
    {id, bytes} = request(1)

    assert {:ok, %Frame{request_id: ^id, payload: "echo:ping", opcode: @reply_opcode}} =
             Link.call(link, bytes, 5_000)

    assert %{server_version: "fake-node"} = Link.info(link)
  end

  test "a wrong password is Rejected and names the fix" do
    node = FakeNode.start(echo_script("another password"))

    assert {:error, %{kind: :rejected, message: message}} = Link.start_link(options(node))
    assert message =~ "CREDENTIALS"
    assert message =~ "Fix:"
    refute message =~ "correct horse battery"
  end

  test "a server that cannot prove it holds the credential is refused and no request is sent" do
    node =
      FakeNode.start(fn socket ->
        FakeNode.login(socket, "ada", "correct horse battery", bad_signature: true)
        FakeNode.read_frame(socket, 500)
      end)

    assert {:error, %{kind: :server_proof_failed, message: message}} =
             Link.start_link(options(node))

    assert message =~ "could not prove it holds the credential"
  end

  test "a pin mismatch refuses before a single application byte is sent" do
    parent = self()

    node =
      FakeNode.start(fn socket ->
        send(parent, {:received, :ssl.recv(socket, 0, 1_000)})
      end)

    wrong = "SHA256:" <> String.duplicate("ab", 32)

    assert {:error, %{kind: :pin_mismatch, message: message, fingerprint: presented}} =
             Link.start_link(options(node, fingerprint: wrong))

    assert presented == node.fingerprint
    assert message =~ node.fingerprint
    assert message =~ wrong
    assert_receive {:received, {:error, _closed_or_timeout}}, 3_000
  end

  test "replies that arrive out of order are matched by request id" do
    node =
      FakeNode.start(fn socket ->
        :ok = FakeNode.login(socket, "ada", "correct horse battery")
        {:ok, first} = FakeNode.read_frame(socket)
        {:ok, second} = FakeNode.read_frame(socket)
        FakeNode.send_frame(socket, @reply_opcode, second.request_id, "for-second")
        FakeNode.send_frame(socket, @reply_opcode, first.request_id, "for-first")
        FakeNode.read_frame(socket, 2_000)
      end)

    {:ok, link} = Link.start_link(options(node))
    {_id1, bytes1} = request(1, "one")
    {_id2, bytes2} = request(2, "two")

    first = Task.async(fn -> Link.call(link, bytes1, 5_000) end)
    # The node reads in arrival order, so the first call is on the wire first.
    Process.sleep(200)
    second = Task.async(fn -> Link.call(link, bytes2, 5_000) end)

    assert {:ok, %Frame{payload: "for-first"}} = Task.await(first)
    assert {:ok, %Frame{payload: "for-second"}} = Task.await(second)
  end

  test "a server that closes mid-request ends the call and names the fix" do
    node =
      FakeNode.start(fn socket ->
        :ok = FakeNode.login(socket, "ada", "correct horse battery")
        {:ok, _frame} = FakeNode.read_frame(socket)
      end)

    {:ok, link} = Link.start_link(options(node))
    {_id, bytes} = request(1)

    assert {:error, %{kind: :connection_ended, message: message}} = Link.call(link, bytes, 5_000)
    assert message =~ "Fix:"
    assert message =~ node.address
  end

  # A timeout that does not apply must fail this test in seconds, by name, not at ExUnit's 60 s.
  @tag timeout: 8_000
  test "a call with no answer times out and leaves the link usable" do
    node =
      FakeNode.start(fn socket ->
        :ok = FakeNode.login(socket, "ada", "correct horse battery")
        {:ok, _silent} = FakeNode.read_frame(socket)
        {:ok, answered} = FakeNode.read_frame(socket)
        FakeNode.send_frame(socket, @reply_opcode, answered.request_id, "late")
        FakeNode.read_frame(socket, 2_000)
      end)

    {:ok, link} = Link.start_link(options(node))
    {_id, silent} = request(1)
    assert {:error, %{kind: :timeout, message: message}} = Link.call(link, silent, 200)
    assert message =~ "Fix:"
    {_id, next} = request(2)
    assert {:ok, %Frame{payload: "late"}} = Link.call(link, next, 5_000)
  end

  test "bytes that are not one frame are refused before the wire, and a repeated id is refused" do
    node =
      FakeNode.start(fn socket ->
        :ok = FakeNode.login(socket, "ada", "correct horse battery")
        {:ok, first} = FakeNode.read_frame(socket)
        Process.sleep(600)
        FakeNode.send_frame(socket, @reply_opcode, first.request_id, "once")
        FakeNode.read_frame(socket, 2_000)
      end)

    {:ok, link} = Link.start_link(options(node))

    assert {:error, %{kind: :bad_request, message: message}} =
             Link.call(link, "not a frame", 1_000)

    assert message =~ "not a frame"

    {_id, bytes} = request(1)
    waiting = Task.async(fn -> Link.call(link, bytes, 5_000) end)
    Process.sleep(200)
    assert {:error, %{kind: :duplicate_request_id}} = Link.call(link, bytes, 1_000)
    assert {:ok, %Frame{payload: "once"}} = Task.await(waiting)
  end

  test "no pin and no known-servers file refuses with the fix, before dialling" do
    assert {:error, %{kind: :no_trust, message: message}} =
             Link.start_link(address: "localhost:7433", user: "ada", password: "x")

    assert message ==
             "No trust option set for localhost:7433. Fix: set fingerprint: to the key the " <>
               "server printed at start, or known_servers: to a trust file, or insecure: true " <>
               "for a local node you can trust."
  end

  test "insecure: true connects and says so on stderr" do
    node = FakeNode.start(echo_script())

    stderr =
      capture_io(:stderr, fn ->
        assert {:ok, link} =
                 Link.start_link(options(node, fingerprint: nil, insecure: true))

        {_id, bytes} = request(1)
        assert {:ok, %Frame{payload: "echo:ping"}} = Link.call(link, bytes, 5_000)
      end)

    assert stderr =~ "verification is off"
    assert stderr =~ node.fingerprint
  end

  describe "known-servers file" do
    setup do
      dir =
        Path.join(System.tmp_dir!(), "hoarddb-link-known-#{System.unique_integer([:positive])}")

      File.mkdir_p!(dir)
      File.chmod!(dir, 0o700)
      on_exit(fn -> File.rm_rf!(dir) end)
      {:ok, path: Path.join(dir, "known_servers")}
    end

    test "a server the file does not know is refused, naming the fix", %{path: path} do
      node = FakeNode.start(fn _socket -> :ok end)

      assert {:error, %{kind: :unknown_server, message: message}} =
               Link.start_link(options(node, fingerprint: nil, known_servers: path))

      assert message =~ node.fingerprint
      assert message =~ "Fix:"
    end

    test "a recorded server connects", %{path: path} do
      node = FakeNode.start(echo_script())
      {:ok, store} = KnownServers.open(path)
      {:ok, key} = key_of(node)
      {:ok, _store} = KnownServers.trust(store, node.address, key)

      assert {:ok, link} = Link.start_link(options(node, fingerprint: nil, known_servers: path))
      {_id, bytes} = request(1)
      assert {:ok, %Frame{payload: "echo:ping"}} = Link.call(link, bytes, 5_000)
    end

    defp key_of(node) do
      {spki, 0} =
        System.cmd("openssl", [
          "pkey",
          "-in",
          Path.join(node.dir, "key.pem"),
          "-pubout",
          "-outform",
          "DER"
        ])

      {:ok, binary_part(spki, byte_size(spki), -32)}
    end
  end
end
