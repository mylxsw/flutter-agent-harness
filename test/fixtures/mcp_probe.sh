#!/bin/sh
set -eu

printf '%s\n' started > probe.trace
while IFS= read -r request; do
  case "$request" in
    *'"method":"initialize"'*)
      printf '%s\n' initialize >> probe.trace
      printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-03-26","capabilities":{"tools":{}}}}'
      ;;
    *'"method":"notifications/initialized"'*)
      printf '%s\n' initialized >> probe.trace
      ;;
    *'"method":"tools/list"'*)
      printf '%s\n' list >> probe.trace
      printf '%s\n' '{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"count","description":"Count records","inputSchema":{"type":"object"}}]}}'
      ;;
    *)
      printf '%s\n' unexpected >> probe.trace
      exit 1
      ;;
  esac
done
printf '%s\n' closed >> probe.trace
