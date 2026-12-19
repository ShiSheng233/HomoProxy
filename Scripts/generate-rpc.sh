#!/bin/bash
# Use pinned tools in the developer's PATH. Generated Go and Swift stubs are committed.
set -eu
cd "$(dirname "$0")/.."
if [[ -x .cache/venv/bin/python ]]; then
  protoc_cmd=(.cache/venv/bin/python -m grpc_tools.protoc)
else
  protoc_cmd=(protoc)
fi
tools="$PWD/.cache/tools/grpc-swift-protobuf/.build"
export PATH="$PWD/.cache/bin:$tools/debug:$tools/checkouts/swift-protobuf/.build/debug:$PATH"
module=dev.shisheng.homoproxy/gateway
"${protoc_cmd[@]}" -I Proto --go_out=Gateway --go_opt=module=$module --go-grpc_out=Gateway --go-grpc_opt=module=$module Proto/*.proto
"${protoc_cmd[@]}" -I Proto --swift_out=Shared/RPC Proto/home.proto
"${protoc_cmd[@]}" -I Proto --swift_out=App/RPC --grpc-swift-2_out=App/RPC --grpc-swift-2_opt=Server=false Proto/control.proto
