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

defmodule Hoarddb.ClientEagerDialTest do
  use ExUnit.Case, async: false

  alias Hoarddb.Client
  alias Hoarddb.Test.FakeRing

  defp options(ring, extra) do
    Keyword.merge(
      [
        seeds: [FakeRing.address(ring, "a")],
        user: "ada",
        password: "correct horse battery",
        fingerprint: ring.fingerprint
      ],
      extra
    )
  end

  test "by default start_link dials nothing" do
    ring = FakeRing.start(["a"])
    {:ok, client} = Client.start_link(options(ring, []))

    assert Client.open_connections(client) == 0
    assert FakeRing.accepts(ring, "a") == 0
  end

  test "eager_dial: true connects and logs in before start_link returns" do
    ring = FakeRing.start(["a"])
    {:ok, client} = Client.start_link(options(ring, eager_dial: true))

    assert Client.open_connections(client) == 1
  end

  test "eager_dial: true returns the login refusal from start_link" do
    ring = FakeRing.start(["a"])

    assert {:error, %Client.Error{kind: :rejected, message: message}} =
             Client.start_link(options(ring, eager_dial: true, password: "wrong password here"))

    assert message =~ "Fix:"
  end

  test "eager_dial: true returns an unreachable seed from start_link" do
    pin = "SHA256:" <> String.duplicate("0", 64)

    assert {:error, %Client.Error{kind: kind}} =
             Client.start_link(
               seeds: ["localhost:1"],
               user: "ada",
               password: "correct horse battery",
               fingerprint: pin,
               eager_dial: true,
               dial_timeout: 2_000
             )

    assert kind in [:connection_failed, :timeout]
  end

  test "eager_dial takes a boolean" do
    ring = FakeRing.start(["a"])

    assert {:error, %Client.Error{kind: :bad_option, message: message}} =
             Client.start_link(options(ring, eager_dial: "yes"))

    assert message =~ "eager_dial"
  end
end
