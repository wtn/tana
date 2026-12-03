# HPACK policy

This document covers the rules of `Tana::HTTP2::HPACK`, compared against RFC 7541 and RFC 9113. When the decoder raises a `Tana::Error`, it carries one of the rule ids below. Capture files in `test/captures/` (recorded using curl 8 with nghttp2 1.69, HAProxy 3, and nginx 1.31) are replayed by `test/test_captures.rb`.

Because HPACK has no client standard outside the RFCs, the entries below cite RFC 7541, RFC 9113, and the captures.

## Rules of RFC 7541 as written

Any HPACK decoding error is a connection error of type `COMPRESSION_ERROR` (RFC 9113 4.3), because after a decoding failure the decoder's dynamic table is out of sync with the peer's table.

| Rule id | RFC 7541 | Condition | Response |
|---|---|---|---|
| `HPACK-INTEGER-TRUNCATED` | 5.1 (implied) | The header block ends mid-integer, or where a string length is expected. | connection error, `COMPRESSION_ERROR` |
| `HPACK-STRING-LENGTH` | 5.2 (implied) | A string length extends past the end of the header block. | connection error, `COMPRESSION_ERROR` |
| `HPACK-HUFFMAN-EOS` | 5.2 | A Huffman-encoded string contains the EOS symbol. | connection error, `COMPRESSION_ERROR` |
| `HPACK-HUFFMAN-PADDING` | 5.2 | Huffman padding is longer than 7 bits, or is not a prefix of the EOS code. | connection error, `COMPRESSION_ERROR` |
| `HPACK-INDEX-ZERO` | 6.1 | An indexed header field uses index 0. | connection error, `COMPRESSION_ERROR` |
| `HPACK-INDEX-RANGE` | 2.3.3 | An index points past the end of the static and dynamic tables. | connection error, `COMPRESSION_ERROR` |
| `HPACK-UPDATE-MISSING` | RFC 9113 4.3.1 | A header block does not begin with a dynamic table size update after the peer acknowledged a `SETTINGS_HEADER_TABLE_SIZE` lower than the current table size. | connection error, `COMPRESSION_ERROR` |
| `HPACK-UPDATE-LIMIT` | 6.3 | A dynamic table size update exceeds the `SETTINGS_HEADER_TABLE_SIZE` advertised by Tana and acknowledged by the peer. | connection error, `COMPRESSION_ERROR` |

Although RFC 7541 does not explicitly name the two "implied" conditions, a truncated header block cannot be decoded, and RFC 9113 4.3 requires `COMPRESSION_ERROR` whenever a field block fails to decompress.

## Narrower than RFC 7541

### `HPACK-UPDATE-POSITION`: dynamic table size update after a header field

RFC 7541 4.2 requires encoders to send dynamic table size updates at the beginning of the first header block after a size change, though it does not explicitly define a decoding error if an update appears later. In all capture files (`curl-table-size-0.txt`, `curl-resize.txt`, `haproxy-table-size-0.txt`, `haproxy-resize.txt`), size updates appear strictly at the start of the header block. Tana rejects mid-block updates with a connection error (`COMPRESSION_ERROR`).

### `HPACK-UPDATE-COUNT`: at most two dynamic table size updates per header block

RFC 7541 6.3 allows a sequence of size updates at the start of a header block, and section 4.2 instructs encoders to signal the smallest size since the previous block followed by the final size. In `curl-resize.txt`, curl sends two updates (0 then 4096) after Tana drops `SETTINGS_HEADER_TABLE_SIZE` to 0 and raises it back to 4096. The other table-size captures send a single update (0), and nginx sends none. Tana caps updates at two per block and rejects more with `COMPRESSION_ERROR`.

### `HPACK-INTEGER-LENGTH` and `HPACK-INTEGER-RANGE`: at most 5 continuation bytes, values up to `2**32 - 1`

RFC 7541 5.1 does not specify a maximum integer size, stating that values or encodings exceeding implementation limits are decoding errors. Because the largest meaningful HPACK integer is a dynamic table size (and `SETTINGS` values are 32-bit per RFC 9113 6.5.1), Tana caps values at `2**32 - 1` and continuation bytes at 5. Redundant zero continuation bytes (such as `1f 80 00` for 31) are accepted within the 5-byte limit. The longest integer in the capture files is 3 bytes (encoding the length of the 22004-byte cookie). Violations raise a connection error (`COMPRESSION_ERROR`).

### `HPACK-LIST-SIZE`: header list size limit

RFC 9113 6.5.2 defines header list size as the sum of each field's name length, value length, and 32 bytes of overhead, and section 10.5.1 allows servers to refuse lists above `SETTINGS_MAX_HEADER_LIST_SIZE`. To keep the dynamic table synchronized with the peer so the connection can stay open, the decoder finishes reading the entire header block before raising `HPACK-LIST-SIZE`. Fields past the limit are decoded and discarded, and indexed references past the limit are not copied, preventing a header block from amplifying memory usage through repeated references to a large table entry. In addition, `HPACK-LIST-OVERFLOW` (`docs/policy/connection.md`) caps post-overflow literal-with-indexing copies at `2 * SETTINGS_MAX_HEADER_LIST_SIZE`.

The largest header list in the captures is the request carrying the 22004-byte cookie. When `HPACK-LIST-SIZE` fires, `Tana::HTTP2::Connection` responds with `:status 431` for request headers and resets the stream with `PROTOCOL_ERROR` for trailers (`docs/policy/connection.md`).

## `SETTINGS_HEADER_TABLE_SIZE` stays at 4096 or higher

nginx 1.31 acknowledges `SETTINGS_HEADER_TABLE_SIZE = 0`, omits the required dynamic table size update, and continues sending literals with incremental indexing (`nginx-table-size-0.txt`, `nginx-resize.txt`), which triggers `HPACK-UPDATE-MISSING`. HAProxy and curl both send the size update properly.

To stay compatible with nginx, Tana advertises a `SETTINGS_HEADER_TABLE_SIZE` of at least 4096 and never lowers it during a connection. As a result, peers never owe a table size update and `HPACK-UPDATE-MISSING` does not trigger behind nginx.

## Encoder choices

RFC 7541 leaves several encoding decisions up to the implementation:

* The encoder's dynamic table size is capped at the value passed to `Encoder.new` (default 4096), regardless of whether the peer advertises a larger `SETTINGS_HEADER_TABLE_SIZE`.
* Strings are Huffman-encoded whenever the Huffman representation is no longer than the raw bytes (matching RFC 7541 C.6, which Huffman-encodes `307` when both forms are 3 bytes).
* `authorization` and `cookie` are written as never-indexed literals (RFC 7541 7.1.3), whereas `set-cookie` is indexed (as in RFC 7541 C.6.3).
* Fields larger than the dynamic table are written as literals without indexing (RFC 7541 4.4).
* Names and values are encoded directly as their raw bytes.

## Left to other layers

HPACK accepts any byte sequence in field names and values. HTTP/2 field validation rules from RFC 9113 8.2 and 8.3 (lowercase names, pseudo-header ordering, and prohibited connection-specific fields) are enforced by `Tana::HTTP2::RequestFields` (`docs/policy/request_fields.md`), and repeated-field rules are enforced by `Tana::Fields` (`docs/policy/fields.md`).

## Open and unverified

* It has not been checked separately whether h2spec expects `COMPRESSION_ERROR` for every rule in the first table and for `HPACK-UPDATE-POSITION`.
* Tana does not enforce a separate Huffman expansion cap beyond `HPACK-LIST-SIZE`. Because Huffman decoding expands input by at most 8/5, the header list size limit already bounds retained decoded bytes.
