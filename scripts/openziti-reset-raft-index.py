#!/usr/bin/env python3
"""Reset the raft index stored in an OpenZiti controller database snapshot.

Run it on ctrl.db from a backup before `ziti agent cluster restore-from-db` (docs/openziti.md,
"Restore"). A snapshot carries the old cluster's raft index, and the new cluster's log starts from
1 again. The controller skips every log entry at or below the stored index, so without this it
reports new writes as successful and drops them until its log catches up. Seen with 2.0.9
(controller/raft/fsm.go Apply, controller/network/network.go ensureRaftIndex).

The value is overwritten in place: bbolt stores a value straight after its key, at a fixed size
here (a type byte and a little-endian int64), and doesn't checksum data pages. The original is kept
as <file>.orig.
"""

import re
import shutil
import struct
import sys

TYPE_INT64 = 3  # boltz.TypeInt64
FIELD = re.compile(rb"raftIndex" + bytes([TYPE_INT64]) + rb"(.{8})", re.DOTALL)


def main():
    if len(sys.argv) != 2:
        sys.exit(f"usage: {sys.argv[0]} <ctrl.db from the backup>")
    path = sys.argv[1]
    with open(path, "rb") as f:
        data = bytearray(f.read())

    # Freed pages can hold older copies, so there may be several
    matches = list(FIELD.finditer(data))
    if not matches:
        sys.exit("No raft index found: wrong file, or the format has changed. Nothing was written.")
    found = [struct.unpack("<q", m.group(1))[0] for m in matches]
    if min(found) < 0:
        sys.exit(f"Unexpected raft index values {found}. Nothing was written.")

    spans = [m.span(1) for m in matches]
    for start, end in spans:
        data[start:end] = struct.pack("<q", 0)

    shutil.copy2(path, path + ".orig")
    with open(path, "r+b") as f:
        for start, end in spans:
            f.seek(start)
            f.write(data[start:end])
    print(f"Raft index reset from {max(found)} to 0 ({len(found)} copies). Original: {path}.orig")


if __name__ == "__main__":
    main()
