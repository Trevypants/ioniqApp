#!/bin/bash
# sign.sh <file> <public key>: signs the file with the key in UPDATE_SIGNING_KEY, and writes <file>.sig.
# The car only knows the public key, so a signature that does not fit it is not kept. The signing key is never on disk.
set -euo pipefail
file=$1
public=$2

openssl pkeyutl -sign -rawin -inkey <(printf '%s\n' "$UPDATE_SIGNING_KEY") -in "$file" -out "$file.sig"
# What every such key starts with, in the form that openssl reads
start=302a300506032b6570032100
if ! openssl pkeyutl -verify -rawin -pubin -keyform DER -inkey <(echo "$start$(cat "$public")" | xxd -r -p) \
    -in "$file" -sigfile "$file.sig"; then
    rm "$file.sig"
    echo "the signing key does not belong to $public" >&2
    exit 1
fi
