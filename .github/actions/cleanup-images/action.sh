#!/usr/bin/env bash
# Safety disable: do not execute registry, graph, reporting, or deletion logic.
set -u

echo "cleanup-images: automatic deletion disabled pending safety audit" >&2
exit 1
