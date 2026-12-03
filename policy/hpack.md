# HPACK policy

The rules of `Tana::HTTP2::HPACK`. A `Tana::Error` from the decoder carries the rule id of one entry below. The capture files are in `test/captures/` and are replayed by `test/test_captures.rb`. The capture versions are curl 8.7.1 (nghttp2 1.69.0), HAProxy 3.5.0 and nginx 1.31.10, recorded on 2026-12-03.

HPACK has no client standard beside the RFC, so the entries cite RFC 7541 and the captures.

## Rules of RFC 7541 as written

A decoding error is a connection error of type COMPRESSION_ERROR (RFC 9113 4.3). After a decoding error the dynamic table of the decoder differs from the table of the peer.

| Rule id | RFC 7541 | Condition | Response |
|---|---|---|---|
| `HPACK-INTEGER-TRUNCATED` | 5.1 (implied) | The header block ends inside an integer, or where a string length is due. | connection error, COMPRESSION_ERROR |
| `HPACK-STRING-LENGTH` | 5.2 (implied) | A string length passes the end of the header block. | connection error, COMPRESSION_ERROR |
| `HPACK-HUFFMAN-EOS` | 5.2 | A Huffman string contains the EOS symbol. | connection error, COMPRESSION_ERROR |
| `HPACK-HUFFMAN-PADDING` | 5.2 | Huffman padding is longer than 7 bits, or is not a prefix of the EOS code. | connection error, COMPRESSION_ERROR |
| `HPACK-INDEX-ZERO` | 6.1 | An indexed header field has index 0. | connection error, COMPRESSION_ERROR |
| `HPACK-INDEX-RANGE` | 2.3.3 | An index is past the end of the static and dynamic tables. | connection error, COMPRESSION_ERROR |
| `HPACK-UPDATE-MISSING` | RFC 9113 4.3.1 | A header block has no dynamic table size update at its start, after the peer acknowledged a SETTINGS_HEADER_TABLE_SIZE below the current size of the table. | connection error, COMPRESSION_ERROR |
| `HPACK-UPDATE-LIMIT` | 6.3 | A dynamic table size update is above the SETTINGS_HEADER_TABLE_SIZE that Tana advertised and the peer acknowledged. | connection error, COMPRESSION_ERROR |

RFC 7541 has no sentence for the two entries marked "implied". A header block that ends inside a representation cannot be decoded, and RFC 9113 4.3 requires COMPRESSION_ERROR for a field block that is not decompressed.

The entries were compared with the text of RFC 7541 and RFC 9113 on 2026-12-03.

## Narrower than RFC 7541

### `HPACK-UPDATE-POSITION`: a dynamic table size update after a header field

- RFC section: RFC 7541 4.2 requires the encoder to send a size update at the beginning of the first header block after the change, and names no decoding error for an update in another position.
- Captures: each size update in the capture files is at the start of a header block (`curl-table-size-0.txt`, `curl-resize.txt`, `haproxy-table-size-0.txt`, `haproxy-resize.txt`).
- Response: connection error, COMPRESSION_ERROR.

### `HPACK-UPDATE-COUNT`: at most 2 dynamic table size updates in a header block

- RFC section: RFC 7541 6.3 and 4.2. The grammar permits a run of size updates at the start of a header block. Section 4.2 tells the encoder to signal the smallest size since the last header block and then the final size.
- Captures: `curl-resize.txt` has one header block with two updates, 0 and then 4096, after Tana's SETTINGS_HEADER_TABLE_SIZE went to 0 and then to 4096. `curl-table-size-0.txt`, `haproxy-table-size-0.txt` and `haproxy-resize.txt` each have one header block with one update, 0. The nginx files have no update.
- Response: connection error, COMPRESSION_ERROR.

### `HPACK-INTEGER-LENGTH` and `HPACK-INTEGER-RANGE`: at most 5 continuation bytes, and a value up to 2**32-1

- RFC section: RFC 7541 5.1 sets no size for an integer and says that an integer above the implementation limits, in value or in length, is a decoding error.
- The largest value with a use is a dynamic table size, and a SETTINGS value has 32 bits (RFC 9113 6.5.1). A string length and an index are bounded by the header block and by the tables.
- A redundant zero continuation byte (`1f 80 00` for 31) is accepted within the 5 bytes.
- Captures: the longest integer in the capture files has 3 bytes (the length of the 22004-byte cookie in the `cookies` files).
- Response: connection error, COMPRESSION_ERROR.

### `HPACK-LIST-SIZE`: the header list size limit

- RFC section: RFC 9113 6.5.2 defines the size as the sum of name length, value length and 32 per field. RFC 9113 10.5.1 permits a server to refuse a larger list.
- The decoder reads the whole header block before it raises, so the dynamic table matches the table of the peer and the connection continues (RFC 9113 10.5.1: the field block is processed unless the connection is closed). Fields past the limit are decoded and dropped, and an indexed field past the limit is not copied, which bounds the memory a header block can claim through references to a large table entry.
- Captures: the largest header list in the capture files is the request with the 22004-byte cookie.
- Response: the request is refused and the connection continues. The status or stream error is chosen with the protocol engine at build step 2.

## SETTINGS_HEADER_TABLE_SIZE is 4096 or above and is not lowered

- nginx 1.31.10 acknowledges SETTINGS_HEADER_TABLE_SIZE 0, sends no dynamic table size update and continues to send literals with incremental indexing (`nginx-table-size-0.txt`, `nginx-resize.txt`). `HPACK-UPDATE-MISSING` ends such a connection. HAProxy 3.5.0 and curl send the update.
- Tana advertises a SETTINGS_HEADER_TABLE_SIZE of 4096 or above and does not lower the setting on a connection, so a peer does not owe a size update and the rule does not fire behind nginx.

## Encoder choices

RFC 7541 leaves these choices open.

- The table size is at most the size given to `Encoder.new` (default 4096), also when the SETTINGS_HEADER_TABLE_SIZE of the peer is larger.
- A string is Huffman-coded when the Huffman form is no longer than the raw form. RFC 7541 C.6 Huffman-codes `307`, where both forms have 3 bytes.
- `authorization` and `cookie` are written as never-indexed literals (RFC 7541 7.1.3). `set-cookie` is indexed, as in RFC 7541 C.6.3.
- A field larger than the table is written as a literal without indexing (RFC 7541 4.4).
- Names and values are encoded as their bytes.

## Left to other layers

HPACK accepts each byte value in names and values. The field rules of RFC 9113 8.2 and 8.3 (lowercase names, the order of pseudo-header fields, connection-specific fields) belong to the request validation of build steps 2 and 3. `Tana::Fields` has the repeated-field rules.

## Open and unverified

- The response for `HPACK-LIST-SIZE`. RFC 9113 10.5.1 names a 431 response and treatment as malformed (a stream error of type PROTOCOL_ERROR).
- Whether h2spec expects COMPRESSION_ERROR for each rule in the first table and for `HPACK-UPDATE-POSITION`.
- A limit on Huffman expansion separate from the header list size. A Huffman string expands by at most 8/5, and the header list size bounds the decoded bytes that are kept.
