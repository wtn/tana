# HPACK policy

`Tana::HTTP2::HPACK` implements HPACK header compression against RFC 7541 and RFC 9113, raising `Tana::Error` with the rule ids below. Captures in `test/captures/` (curl 8 with nghttp2 1.69, HAProxy 3, and nginx 1.31) are replayed by `test/test_captures.rb`.

## Rules of RFC 7541 and RFC 9113 as written

Because a decoding error leaves the dynamic table out of sync with the peer, every HPACK failure other than `HPACK-LIST-SIZE` terminates the connection with `COMPRESSION_ERROR` (RFC 9113 4.3):

| Rule id | Section | Condition | Response |
|---|---|---|---|
| `HPACK-INTEGER-TRUNCATED` | RFC 7541 5.1 | Header block ends mid-integer or before a required string length. | connection error, `COMPRESSION_ERROR` |
| `HPACK-STRING-LENGTH` | RFC 7541 5.2 | String length extends past the end of the header block. | connection error, `COMPRESSION_ERROR` |
| `HPACK-HUFFMAN-EOS` | RFC 7541 5.2 | Huffman-encoded string contains the EOS symbol. | connection error, `COMPRESSION_ERROR` |
| `HPACK-HUFFMAN-PADDING` | RFC 7541 5.2 | Huffman padding exceeds 7 bits or is not a prefix of the EOS code. | connection error, `COMPRESSION_ERROR` |
| `HPACK-INDEX-ZERO` | RFC 7541 6.1 | Indexed header field uses index `0`. | connection error, `COMPRESSION_ERROR` |
| `HPACK-INDEX-RANGE` | RFC 7541 2.3.3 | Index exceeds the combined static and dynamic table length. | connection error, `COMPRESSION_ERROR` |
| `HPACK-UPDATE-MISSING` | RFC 9113 4.3.1 | Header block omits a required dynamic table size update after acknowledging a reduced `SETTINGS_HEADER_TABLE_SIZE`. | connection error, `COMPRESSION_ERROR` |
| `HPACK-UPDATE-LIMIT` | RFC 7541 6.3 | Dynamic table size update exceeds the acknowledged `SETTINGS_HEADER_TABLE_SIZE`. | connection error, `COMPRESSION_ERROR` |

## Narrower than RFC 7541

* `HPACK-UPDATE-POSITION`: rejects dynamic table size updates appearing after the first header field (`COMPRESSION_ERROR`). RFC 7541 4.2 requires updates at the start of the block, matching all captures (`curl-table-size-0.txt`, `curl-resize.txt`, `haproxy-table-size-0.txt`, `haproxy-resize.txt`).
* `HPACK-UPDATE-COUNT`: allows at most two dynamic table size updates per block (`COMPRESSION_ERROR`), covering RFC 7541 4.2's minimum-then-final update sequence (`curl-resize.txt` sends `0` then `4096`).
* `HPACK-INTEGER-LENGTH` and `HPACK-INTEGER-RANGE`: cap variable-length integers at 5 continuation bytes and `2**32 - 1` (`COMPRESSION_ERROR`), matching 32-bit HTTP/2 `SETTINGS` values (redundant zero continuation bytes within 5 bytes pass).
* `HPACK-LIST-SIZE`: enforces `SETTINGS_MAX_HEADER_LIST_SIZE` (sum of name bytes, value bytes, and 32 bytes per entry, RFC 9113 6.5.2 and 10.5.1). To keep the dynamic table synchronized without closing the connection, the decoder finishes scanning the block while discarding overflow entries without copying indexed values, and `HPACK-LIST-OVERFLOW` ([connection.md](connection.md)) caps post-overflow literal-with-indexing copies at `2 * SETTINGS_MAX_HEADER_LIST_SIZE`. `Tana::HTTP2::Connection` answers request heads with `:status 431` and resets trailer streams with `PROTOCOL_ERROR`.

## `SETTINGS_HEADER_TABLE_SIZE` compatibility with nginx

nginx 1.31 acknowledges `SETTINGS_HEADER_TABLE_SIZE = 0` without emitting the required dynamic table size update and continues sending indexed literals (`nginx-table-size-0.txt`, `nginx-resize.txt`). To remain compatible with nginx, Tana advertises `SETTINGS_HEADER_TABLE_SIZE >= 4096` and never lowers it mid-connection, so peers never owe a table size reduction.

## Encoder choices

* The encoder dynamic table is capped at the size passed to `Encoder.new` (default 4,096 bytes), even if the peer advertises a larger limit.
* Strings use Huffman encoding whenever the encoded length is less than or equal to the raw byte length (matching RFC 7541 C.6).
* `authorization` and `cookie` use never-indexed literals (RFC 7541 7.1.3), `set-cookie` is indexed (RFC 7541 C.6.3), and fields larger than the dynamic table use non-indexed literals (RFC 7541 4.4).
* Field syntax and repetition rules are left to `Tana::HTTP2::RequestFields` ([request_fields.md](request_fields.md)) and `Tana::Fields` ([fields.md](fields.md)).

## Unverified

* Separate `h2spec` assertions for `HPACK-UPDATE-POSITION` have not been audited individually.
* Tana enforces no separate Huffman expansion ratio limit because Huffman expands bytes by at most `8/5`, which is already bounded by `HPACK-LIST-SIZE`.
