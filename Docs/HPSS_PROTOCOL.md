# High Performance Screen Sharing

Apple's High Performance Screen Sharing (HPSS) protocol lets a client access a
Mac using its built-in Screen Sharing service. It extends the Remote Framebuffer
(RFB) protocol with authentication, encrypted control messages, virtual displays
and separate media streams over UDP.

This document describes the part of HPSS understood through the development of
[Vicinia](https://codeberg.org/danielebufarini/vicinia), a native iPhone and iPad
client. It covers Adaptive mode, including HEVC 4:4:4 video, AAC-ELD audio,
remote input, cursor shapes, clipboard exchange and native file copy.

HPSS is not a publicly specified protocol in its entirety. This is an unofficial,
partial description of the wire formats and behavior implemented by Vicinia. It
is not an Apple specification. Some fields are reproduced from interoperable
messages without their full meaning being known.

Wire layouts below describe what the client implements and tests. Observed
host behavior applies to the tested sessions. Interpretations of fields with
incomplete evidence are identified where they occur. Receiver policy, such
as buffering, finalization and file staging, describes Vicinia’s choices.

## Protocol overview

An HPSS session uses a TCP connection for authentication and control, and two UDP
connections for media. The TCP connection stays open while the media streams are
active. Media keys and port numbers are exchanged through the control channel.

```mermaid
flowchart LR
    subgraph Client
        C[Control channel]
        V[Video receiver]
        A[Audio receiver]
    end
    subgraph Mac[macOS Screen Sharing]
        S[Control service]
        H[HEVC encoder]
        E[AAC-ELD encoder]
    end
    C <-->|TCP: RFB, encrypted control, clipboard and file copy| S
    S -.->|Media ports and negotiation| H
    S -.->|Media ports and negotiation| E
    H -->|SRTP video| V
    V -->|SRTCP feedback| H
    E -->|SRTP audio| A
    A -->|SRTP keepalive and SRTCP| E
```

| Channel | Transport | Purpose |
| --- | --- | --- |
| Control | TCP, normally port 5900 on the Mac | Authentication, encryption, display configuration, input, cursor, clipboard, file copy and media negotiation |
| Video | UDP, negotiated server port | HEVC RTP and RTCP feedback |
| Audio | UDP, negotiated server port | AAC-ELD RTP, keepalive and RTCP |

Vicinia binds local UDP ports 5900 (audio) and 5901 (video). These are the ports
used by its interoperable configuration, not a claim that all clients must use
them. The Mac supplies its own media ports during negotiation.

Unless otherwise stated, integers in the layouts below are big-endian. `u8`,
`u16`, `u32` and `u64` denote unsigned integers of the corresponding width;
`i32` denotes a signed 32-bit integer. Offsets are zero-based, lengths are in
bytes, and hexadecimal values are prefixed with `0x`. Spaces in byte sequences
are for readability. Protocol Buffers use their own standard wire encoding.

## Establishing a session

The following sequence describes the working Adaptive-mode path. A server may
send status messages and several framebuffer rectangles during negotiation;
media port information can arrive before the control encryption switch.

```mermaid
sequenceDiagram
    participant C as Client
    participant M as Mac
    M->>C: RFB 003.889 banner
    C->>M: RFB 003.889 banner
    M->>C: Security types
    C->>M: Type 33 and RSA1 key request
    M->>C: RSA public key
    Note over C: Verify host key
    C->>M: RSA-encrypted username (c2s1)
    M->>C: SRP challenge
    C->>M: SRP public value and M1 (c2s2)
    M->>C: M2 and SecurityResult
    Note over C: Verify M2 before continuing
    C->>M: ClientInit (0xC1)
    M->>C: ServerInit
    C->>M: ViewerInfo and 0x12 encryption start
    C->>M: SetDisplayConfiguration (0x1D)
    C->>M: SetEncodings (opening list)
    M->>C: Framebuffer rectangle 1103 (wrapped key and IV)
    C->>M: Plaintext 0x12 encryption toggle
    C->>M: Encrypted SetEncodings (full list)
    M->>C: Media message 1 (ports), if not already received
    Note over C: Bind UDP and create media keys
    C->>M: Encrypted MediaStreamOptions (0x1C)
    C->>M: Non-incremental FramebufferUpdateRequest
    M->>C: Media message 2 (answer) and display layout
    M-->>C: Protected media packets over UDP
    C-->>M: Protected feedback over UDP
```

The order of the media answer and the display layout is not significant in this
diagram. Vicinia waits for an authoritative single-display layout matching the
negotiated video canvas before presenting the new stream. Media packets can arrive
before that point. Vicinia requires the HPSS banner and the RSA1/SRP security
type shown above. It supplies no standard RFB fallback when either is absent.

### Authentication

The server advertises `RFB 003.889\n` (12 bytes). It then sends a one-byte count
followed by that many security type bytes. Vicinia selects security type 33
(`0x21`), an Apple authentication scheme using RSA and SRP-6a. It does not fall
back to another security type.

The initial key request is:

```text
21 00 00 00 0a 01 00 52 53 41 31 00 00 00 00
```

The response begins with `u32 body_length`, followed by a body containing a
two-byte prefix, `u32 der_length` and the DER-encoded SubjectPublicKeyInfo.
The RSA key used by this profile is 2048 bits. Vicinia fingerprints the DER
bytes with SHA-256 and uses trust on first use (TOFU): the fingerprint of an
unknown host is accepted and saved automatically during the connection process,
without a separate user confirmation. On subsequent connections, the host key
must match the saved fingerprint. A changed key is rejected and requires explicit
trust repair; it is never replaced automatically. First-use trust does not
independently verify the host identity and retains the risk of a man-in-the-middle
attack on the initial connection.

The first client authentication envelope (`c2s1`) is 654 bytes including its
length prefix:

```text
u32 650
01 00 "RSA1" 00 02
u16 256
bytes[256] RSA ciphertext
bytes[384] zero padding
```

The RSA ciphertext uses PKCS#1 v1.5 encryption of the following plaintext:

```text
u32 inner_length
u32 username_length
bytes[username_length] UTF-8 username
00 00 00
```

`inner_length` includes the username length field and the three trailing zero
bytes. The password is not part of this RSA envelope.

The successful server challenge and proof envelopes use the following framing:

```text
u32 total_length
u32 step
u16 x
u32 payload_length
bytes[payload_length] payload
```

`total_length = 10 + payload_length` and `x = payload_length + 4`.
The challenge payload contains:

| Field | Encoding |
| --- | --- |
| Control | `u8`, zero |
| SRP modulus N | `u16 length`, bytes |
| Generator g | `u16 length`, bytes |
| Salt | `u8 length`, bytes |
| Server public value B | `u16 length`, bytes; 512 or fewer, see below |
| PBKDF2 iteration count | `u64` |
| Options | `u16 length`, bytes; includes `mda=SHA-512` |

The working SRP profile uses the 4096-bit group from RFC 5054 Appendix A, with
generator 5. It uses SHA-512 and a password derivation step based on
PBKDF2-HMAC-SHA512, producing 128 bytes. The SRP identity in the hash formulas
is empty, even though the actual username was sent in the RSA envelope.

Let `H` denote SHA-512, `PAD` denote a 512-byte big-endian representation,
`||` denote concatenation and `a` denote the client's private random value.
The implemented calculations are:

```text
x  = H(salt || H(":" || PBKDF2-HMAC-SHA512(password, salt, iterations, 128)))
k  = H(N || PAD(g))
A  = g^a mod N
u  = H(PAD(A) || PAD(B))
S  = (B - k * g^x)^(a + u*x) mod N
K  = H(PAD(S))
M1 = H((H(N) XOR H(PAD(g))) || H(empty) || salt || PAD(A) || PAD(B) || K)
M2 = H(PAD(A) || M1 || K)
wrap_key = first 16 bytes of SHA-256(K)
```

Hashes used in modular arithmetic are interpreted as big-endian integers. The
client validates the group, generator and challenge parameters, and rejects
degenerate public values and computations.

`PAD(B)` is not always what arrives. The Mac writes the integers of the
challenge at minimal length, without leading zero bytes, and computes its side
of the proof over the 512-byte values. When the most significant byte of `B`
is zero, `B` arrives as 511 bytes or fewer and the challenge payload is shorter
by the same amount. The client accepts any length from 1 to 512 bytes and pads
`B` to 512 bytes in `u` and `M1`. A proof computed over the shorter bytes as
received does not match the Mac's.

The grounds for this are of four kinds:

- **Host behavior, established on macOS 27.3.** Static inspection of the
  Screen Sharing host shows that it takes the length of each integer from its
  significant bytes and verifies the proof with the system SRP library under
  that library's default conventions. Called offline in the same way, with
  synthetic accounts, the library accepted the calculation above for 511-byte
  and 512-byte values of `B`, and refused a proof in which `u` or `M1` used
  the 511-byte form. It also accepted the calculation when `A` or `S` began
  with a zero byte. Other macOS releases were not examined.
- **Observed challenge lengths.** With the 32-byte salt and the 80-byte
  options string of the tested hosts, the challenge payload is 1155 bytes for
  a 512-byte `B`. It was 1155 bytes in every recorded session but one, and
  1154 bytes in one session with a macOS 27.3 host.
- **Expected frequency, calculated.** `B` is in effect uniformly distributed
  below N, whose most significant byte is `FF`. About one challenge in 256
  should carry a 511-byte `B`, and about one in 65,536 a shorter one. The
  recorded sessions are too few to measure this.
- **Attribution of the 1154-byte challenge, inferred.** In that session the
  client hashed `B` as received, and the Mac answered a correct password with
  the failure envelope described below. The value of `B` was not recorded.
  That the missing byte was its leading zero, and that the mismatch caused the
  rejection, follows from the field lengths and from the offline result, not
  from that session's values. A sign-in with a short `B` and the padded
  calculation has not yet been observed against a Mac.

The second client envelope (`c2s2`) is 1080 bytes including its length prefix:

```text
u32 1076
01 00 "RSA1" 00 02
u16 (payload_length + 4)
u32 payload_length
u16 512 | bytes[512] PAD(A)
u8 64   | bytes[64] M1
u16 options_length | bytes[options_length] echoed options
u8 16   | bytes[16] client random
zero padding to the declared 1076-byte body length
```

The final successful proof payload starts with `u8 64`, 64 bytes of M2,
`u8 random_length` and the server random bytes. A four-byte RFB SecurityResult
follows the envelope. Both a zero result and a matching M2 are required.
A wrong password on the observed macOS 27.2.1 host produced a short failure
envelope (`total_length = 6`, `u32 step`, `u16 0`) without a server proof. A
macOS 27.3 host sent the same envelope in the session with the 1154-byte
challenge described above.

### Client initialization

After authentication, the client sends `0xC1` as ClientInit. The server replies
with the normal RFB ServerInit structure: width, height, a 16-byte pixel format,
a four-byte name length and the name.

An optional prefix in the ServerInit name declares the client message types the
host accepts for this connection. The prefix is 22 bytes. It starts with two
zero bytes, followed by a big-endian `u32` server-flags word and a 16-byte
acceptance bitmap. Type `t` uses mask `0x80 >> (t % 8)` in bitmap byte
`t / 8`, with byte indices starting at zero. Precision scroll (`0x17`) is
bit `0x01` of bitmap byte 2, at offset 8 from the start of the name. File
copy (`0x22`) is bit `0x20` of bitmap byte 4, at name offset 10. An ordinary
name or a truncated prefix declares no supported messages to Vicinia. The
client treats server flag bit 0 as an observe-only restriction for file copy.
The wider meaning of the flags word is unknown.

A Mac running macOS 27.3 was observed to send the flags word `0x00000052` and
the bitmap `BF F6 E7 2F EE` followed by eleven zero bytes. By the rule above
it declares 30 message types: `0x00`, `0x02`–`0x0B`, `0x0D`, `0x0E`,
`0x10`–`0x12`, `0x15`–`0x17`, `0x1A`, `0x1C`–`0x22` and `0x24`–`0x26`. A
declared type says only that the host accepts the message on this connection.
Vicinia relies on the declaration for `0x17` and `0x22` alone; what the host
does with a declared type that Vicinia never sends, `0x25` and `0x26` among
them, has not been established.

The next message is ViewerInfo (`0x21`, 66 bytes):

```text
u8 0x21 | u8 0 | u16 0x003E | u16 1
u32 viewer_app
u32 app_major | u32 app_minor | u32 app_patch
u32 os_major  | u32 os_minor  | u32 os_patch
bytes[32] capability_bitmap
```

Vicinia identifies itself with `viewer_app = 0x5643`, rather than using the
identity of Apple's viewer. Its capability bitmap has the following nonzero
bytes (all other bytes are zero):

| Offset | Value |
| --- | --- |
| 0 | `0xB0` |
| 2 | `0x0C` |
| 3 | `0x03` |
| 4 | `0x90` |
| 10 | `0x40` |

The meaning of every individual capability bit has not been established.

ViewerInfo is followed by the plaintext encryption-start message:

```text
12 00 00 01 00 01 00 01 00 00 00 01
```

The client requests its virtual display and sends SetEncodings without encoding
1010. Once the server supplies the first encryption key and IV, the client
sends the following plaintext toggle:

```text
12 00 00 02 00 01 00 00
```

All subsequent control messages are carried in encrypted records. The client
sends SetEncodings again, this time including encoding 1010.

## Control encryption

The encryption rectangle has encoding 1103 (`0x44F`) and a fixed 36-byte body:

```text
u32 generation
bytes[16] encrypted_key
bytes[16] encrypted_iv
```

The key and IV are unwrapped separately with AES-128-ECB, using the initial
SRP-derived wrap key. They initialize persistent AES-128-CBC contexts, one per
direction. Both start with the supplied IV. The unwrapped key also becomes the
wrap key used for nested pointer encryption and any later key rotation.

Each encrypted record on TCP is framed as follows:

```text
u16 ciphertext_length
bytes[ciphertext_length] ciphertext
```

The CBC plaintext is:

```text
u16 body_length
bytes[body_length] body
bytes[0..15] filler
bytes[20] SHA-1(u32 sequence || body_length || body || filler)
```

The filler makes the complete plaintext a multiple of 16 bytes; Vicinia uses
random filler. There is no separate PKCS#7 padding. Sequence counters start at
zero independently in each direction and advance once per record, modulo 2^32.
CBC chaining continues across records. The SHA-1 trailer is not an HMAC.

The accepted ciphertext length is 32 to 65,520 bytes, in multiples of 16. This
allows a body of up to 65,498 bytes in one record. An RFB message may span several
records, and a record may contain more than one RFB message. The receiver must
parse the concatenated plaintext by message grammar, not record boundaries.

Vicinia supports later 1103 key rotations by replacing the CBC contexts and wrap
key while retaining sequence counters. This path is covered by local tests, but
its source explicitly states that later rotation has not been exercised in a
capture. It should not be treated as verified host behavior.

The control channel is not TLS, and its cipher and integrity construction should
not be confused with a modern AEAD protocol. Host verification, server-proof
verification and fail-closed record parsing are important for this profile. This
document does not establish its suitability for exposure to the Internet.

## Control messages

The control channel carries ordinary RFB messages and Apple-specific extensions.
Some opcodes have different meanings in different directions or protocol phases.

### Client to Mac

| Type | Message | Layout or purpose |
| --- | --- | --- |
| `0x02` | SetEncodings | `u8 type, u8 pad, u16 count, i32[count] encodings` |
| `0x03` | FramebufferUpdateRequest | `u8 type, u8 incremental, u16 x, y, width, height` |
| `0x04` | KeyEvent | `u8 type, u8 down, u16 pad, u32 keysym` |
| `0x09` | Update rearm | Native update/cursor rearming; followed by a full update request |
| `0x0B` | Pasteboard request | Eight bytes; see Clipboard |
| `0x10` | Encrypted pointer event | Opcode, click flags and one 16-byte AES block |
| `0x12` | Encryption control | Plaintext start and toggle during setup |
| `0x15` | Pasteboard monitoring | Eight bytes; see Clipboard |
| `0x17` | Precision scroll | 58-byte scroll-wheel or 36-byte gesture-scroll message |
| `0x1C` | MediaStreamOptions | Adaptive media offer |
| `0x1D` | SetDisplayConfiguration | Virtual display request |
| `0x1F` | Pasteboard data | Compressed pasteboard archive |
| `0x21` | ViewerInfo | Viewer identity and capabilities during setup |
| `0x22` | File copy | Transfer commands and item data; see File copy |

### Mac to client

| Type | Message | Layout or purpose |
| --- | --- | --- |
| `0x00` | FramebufferUpdate | `u8 type, u8 pad, u16 rectangle_count`, then rectangles |
| `0x02` | Bell | One byte |
| `0x03` | ServerCutText | `u8 type, bytes[3] pad, u32 length, bytes[length]` |
| `0x14` | MiscStatus | `u8 type, u8 pad, u16 body_length, body` |
| `0x1E` | Drop destination | `u8 type, bytes[3] pad, u32 drag, u32 length, path`; see File copy |
| `0x1F` | Pasteboard data | Compressed pasteboard archive |
| `0x20` | Drag | `u8 type, bytes[3] pad, u32 drag, u32 uncompressed, u32 compressed`, archive |
| `0x22` | File copy | Item records, item data and transfer results; see File copy |

The MiscStatus command is the big-endian `u16` at body offset 2, when the body
contains at least four bytes. Command 2 indicates a pasteboard change. Command
4 is handled as a status/heartbeat message.

A framebuffer rectangle starts with a 12-byte header:

```text
u16 x | u16 y | u16 width | u16 height | i32 encoding
```

The encoding determines the length and interpretation of the body.

| Encoding | Body framing | Known use |
| --- | --- | --- |
| 6, 16 | `u32 length`, bytes | zlib / ZRLE pixels; skipped in Adaptive mode |
| -223 | No body | DesktopSize |
| 1002 | `u16 length`, bytes | Delimited metadata |
| 1010 (`0x3F2`) | `u16 length`, bytes | Media stream messages |
| 1011 (`0x3F3`) | `u16 length`, bytes | Delimited metadata |
| 1103 (`0x44F`) | 36 bytes | Encryption key and IV |
| 1104 (`0x450`) | `u32 cache_id, u32 length`, bytes | Cursor shape or cache selection |
| 1105 (`0x451`) | `u16 length`, bytes | Display layout |
| 1107 (`0x453`) | `u16 length`, bytes | Delimited metadata |
| 1109 (`0x455`) | `u16 length`, bytes | Host keyboard status |
| 1110 (`0x456`) | `u16 length`, bytes | Delimited metadata |
| 1100, 1101 | Unknown | Advertised by the client, not received in the documented observations |

Vicinia advertises the following ordered list:

```text
1010, 1011, 1002, 6, 16, 1104, 1100, -223, 1101, 1105, 1107, 1109, 1110
```

A known-length message can be skipped when its contents are not needed. A message
or rectangle without known framing cannot be safely skipped; Vicinia closes the
session rather than guessing where the next message starts.

## Virtual displays

The client requests a dynamic virtual display using SetDisplayConfiguration
(`0x1D`). The following is the interoperable single-display configuration used
by Vicinia, not a complete schema for all display types:

```text
u8 0x1D | u8 0 | u16 (8 + descriptor_length)
u16 1 | u16 1 | u32 0
bytes[descriptor_length] descriptor
```

The descriptor contains a fixed header followed by five 28-byte mode entries.
The descriptor length is `0x9C + 28 * mode_count`.

| Descriptor offset | Format | Value or meaning |
| --- | --- | --- |
| `0x00` | `u16` | Descriptor length |
| `0x02` | bytes | UTF-8 name, zero-filled field (up to 119 bytes of name) |
| `0x7A` | `u32` | Dynamic resolution flag, 1 |
| `0x7E` | `u32` | Virtual display type, 4 |
| `0x82`, `0x86` | float32 | Physical width and height in mm (369.45456, 207.81818 in this profile) |
| `0x8A`, `0x8E` | `u32` | Maximum backing dimensions, 3840 × 2160 |
| `0x92`, `0x94` | `u16` | Zero in this profile |
| `0x96` | `u32` | 7; full meaning unknown |
| `0x9A` | `u16` | Number of mode entries |
| `0x9C` | entries | Mode table |

Each mode contains four `u32` dimensions (backing width, backing height, logical
width, logical height), a big-endian IEEE 754 float64 refresh rate and a `u32`
flags field. Vicinia requests 60 Hz with zero mode flags, and builds its five modes
by scaling the logical templates `(1920,1080)`, `(1440,900)`, `(1920,1080)`,
`(1440,810)` and `(1312,848)` to the target dimensions. Backing dimensions are
then derived using the requested HiDPI scale.

The host reports the actual layout in encoding 1105. Its body has a 20-byte
header followed by 56-byte display entries:

| Body offset | Format | Meaning |
| --- | --- | --- |
| 2, 4 | `u16` | Scaled canvas width, height |
| 6, 8 | `u16` | Backing canvas width, height |
| 18 | `u16` | Display count |
| `20 + 56*i + 20` | four `u16` | Logical rectangle of display i |
| `20 + 56*i + 28` | four `u16` | Backing rectangle of display i |

The rectangles are stored as `y0, x0, y1, x1`, with the end coordinates exclusive.
Other layout fields are not interpreted here. The reported layout, rather than
the requested resolution, is authoritative for input and presentation.

On each layout notification, including one with unchanged geometry, the working
client rearms native updates with:

```text
09 00 00 01 ff ff ff ff
u16 0 | u16 0 | u16 scaled_width | u16 scaled_height
```

It follows this with a non-incremental framebuffer update request covering
`0, 0, 0xFFFF, 0xFFFF`. A layout notification alone does not initiate a media
offer. A fresh media message 1 is needed to negotiate another media stream.
Vicinia treats a fresh port announcement as a negotiation trigger even when
the display geometry is unchanged. For changed layouts, the client suspends
input while switching geometry and resumes it after a coherent presentation
of the new stream. This is a client policy for avoiding input in stale
coordinates.

## Media negotiation

Encoding 1010 carries media stream messages from the Mac. The first two bytes of
the body are the message kind:

| Kind | Meaning | Known fields |
| --- | --- | --- |
| 1 | Media initialization | `u16` audio, video and second-video ports at offsets 8, 14 and 20; body at least 24 bytes |
| 2 | Media answer | Three `u16` blob lengths at offsets 8, 10 and 12; blobs from offset 18, in audio/video/second-video order |
| 3 | Media error | Two `u32` values (error type and sub-code) at offsets 8 and 12 |

The Mac announces the ports before the client sends MediaStreamOptions (`0x1C`).
The offer contains the media descriptions and the SRTP master key material. It
is sent through the encrypted control channel, followed by a non-incremental
framebuffer update request.

### MediaStreamOptions

Let `a` and `v` be the lengths of the audio and video binary property lists,
and let `p = 0x80 + a`. The message has the following layout:

| Offset | Size | Value or meaning |
| --- | ---: | --- |
| `0x00` | 1 | `0x1C` |
| `0x01` | 1 | Zero |
| `0x02` | 2 | `a + v + 0xD8` (body length) |
| `0x04` | 2 | Version/value 3 |
| `0x06` | 4 | Configuration flags, `0x05` or `0x04` |
| `0x0A` | 2 | `a` |
| `0x0C` | 2 | `v` |
| `0x0E` | 6 | Zero |
| `0x14` | 16 | Call identifier bytes |
| `0x24` | 46 | Audio key and salt, client to Mac |
| `0x52` | 46 | Audio key and salt, Mac to client |
| `0x80` | a | Audio property list |
| p | 46 | Video key and salt, client to Mac |
| p + 46 | 46 | Video key and salt, Mac to client |
| p + 92 | v | Video property list |

The complete message is `a + v + 0xDC` bytes. Configuration bit 0 requests the
60 fps first video stream, bit 1 enables the second video stream when set, and
bit 2 suppresses the cursor in the video. Vicinia sets bit 2 and leaves the
second video stream disabled. It sets bit 0 in its Local Network mode and
clears it in its Internet mode (see [Connection modes](#connection-modes)).

Each property list contains:

| Key | Value |
| --- | --- |
| `avcMediaStreamOptionRemoteEndpointInfo` | Protobuf-encoded endpoint description |
| `avcMediaStreamNegotiatorMode` | 7 for video (5 in Vicinia's Internet mode), 8 for audio |
| `avcMediaStreamNegotiatorMediaBlob` | zlib-compressed protobuf |
| `avcMediaStreamOptionCallID` | Uppercase UUID string |

The endpoint description has varint fields 1 and 2 set to 0 and 1, and string
fields 3, 4 and 5 containing the hardware model, `1.0.0` and OS build string in
the working profile.

### MediaBlob

Only part of the protobuf schema is understood. The following tables describe
the emitted values. Fields with no established semantics are listed as values,
not assigned speculative names. All numeric entries are varints unless indicated
otherwise.

| Top-level field | Value |
| --- | --- |
| 1, 2 | 1, 1 |
| 3 | Audio description (length-delimited, audio offer only) |
| 5 | Video description (length-delimited, video offer only) |
| 6 | Client name (UTF-8) |
| 8 | 0 |
| 9 | Repeated bitrate-tier entries (length-delimited) |
| 13 | Unix timestamp in nanoseconds |
| 14, 16, 18 | 2, 0, 1 |

The video description uses field 1 for the viewer's video SSRC, field 2 set to
1, field 3 for the codec bank, field 6 for the number of tiles (4), and fields
7, 8, 9 and 12 set to 1, 63, 1 and 1 respectively. Vicinia's Internet mode
sets field 6 to 1 and field 8 to 3 (see [Connection modes](#connection-modes)).

The codec bank that yields HEVC 4:4:4 in the observed profile contains:

- Field 1: 100.
- Field 2: two nested entries with fields `(1, 2, 3, 4)` set to
  `(1, 1, 50115, 0)` and `(1, 2, 50115, 0)`.
- Field 3: the UTF-8 parameter string below.
- Field 4: 14.

```text
FLS;LF:-1;POS:5;EOD:1;HTS:2;RR:3;POSE:4;AR:16/9,5/8;XR:16/9,5/8;
```

The individual tokens in this string are not fully understood. The bank was
selected because it produces the required HEVC profile, not on the basis of a
complete codec negotiation specification. The `EOD:1` token is consistent with
the end-of-update declarations observed in the HEVC stream (see
[End of update](#end-of-update)). Its presence in the offer does not by itself
establish that the host provides usable declarations.

The audio description uses field 1 for the viewer's audio SSRC, fields 2 and 3
set to zero, field 4 for the requested bitrate, and fields 5 and 6 set to zero.
The top-level bitrate entries (field 9) are preserved in the following order;
columns correspond to nested fields 1, 2 and 3. A dash means the field is absent.

| Field 1 | Field 2 | Field 3 |
| ---: | ---: | ---: |
| 0 | 40000000 | 12288 |
| 0 | 6000000 | 131072 |
| 4074 | 0 | 16384 |
| 16 | 4100 | — |
| 0 | 75000000 | 524288 |
| 0 | 20000000 | 98304 |
| 4 | 6500 | — |
| 0 | 60000000 | 262144 |
| 1 | 299 | — |
| 0 | 100000000 | 1048576 |

The answer supplies the negotiated media descriptions. In the video description
(top-level field 5), fields 4, 5 and 6 contain the canvas width, height and tile
count respectively, and field 7 indicates long-term reference picture (LTRP)
support. The LTRP flag must be read from the first video answer blob, not from the
audio or second-video blob. The video answer can contain a binary property list
or a bare zlib-compressed negotiator blob.

### Stripe count

Field 6 of the offered video description asks for a number of pictures per
desktop update. Vicinia offers 4, or 1 in its Internet mode. In the observed
sessions, all offered in mode 7:

| Offered | Answer field 6 | Stream received |
| ---: | --- | --- |
| 4 | 4, in every recorded session | Four stripes, one SSRC each |
| 1 | Absent | One full-canvas picture per update on one SSRC (see [One picture per update](#one-picture-per-update)) |

The answer to the offer of 1 left the count out while still carrying the LTRP
flag, so a reader of the answer must not treat one missing field as a
missing description.

Vicinia accepts an answer that confirms the offered count or names no count.
Any other answered count, including an explicit zero, ends media negotiation
before video is processed, because the receiver would otherwise treat a stream
of another structure as the one it offered. This is a client rule. Counts
other than 1 and 4 have not been offered, and no host answer with a count
different from the offered one has been observed.

### Connection modes

Vicinia lets the user choose, for each saved Mac, how that Mac is reached:
Local Network, the default, or Internet, meant for a VPN, a cellular or
another constrained path. The choice changes four values of the video offer
and nothing else in it:

| Value | Local Network | Internet |
| --- | ---: | ---: |
| `avcMediaStreamNegotiatorMode` of the video property list | 7 | 5 |
| Configuration flags | `0x05` | `0x04` |
| Video description field 6 | 4 | 1 |
| Video description field 8 | 63 | 3 |

The Local Network values are those of every session this document reports,
unless a section says otherwise. The Internet values describe the client's
implementation.

The following observations concern one session with these values: one Mac running macOS 27.2.1, one
iPad Pro, a display of 2752 × 2024 backing pixels, over a VPN tunnel carried
by a cellular hotspot. The measurements in this list are specific to that session.

- The answer named no picture count. The host's media service logged mode 5,
  one tile per frame, pixel format `420f`, 30 frames per second, and a
  transmit range of 333,000 to 6,000,000 bit/s.
- The stream was HEVC with `chroma_format_idc = 1` on a single SSRC.
- The answered canvas and the parameter sets were 2752 × 2048, and 1664 × 2176
  for a display of 1642 × 2160 after a rotation: each dimension rounded up to
  a multiple of 32. Showing the top left part at the display's size gave a
  complete desktop and a correctly aimed pointer to the eye; no pixel-level
  comparison was made.
- The answer enabled LTRP. The client sent no acknowledgment and the session
  ran normally.
- With the client reporting 60,000 kbit/s in `RCTL`, the host's target stayed
  at 5,490 kbit/s and its actual rate between 0.03 and 3.5 Mbit/s. No
  reduction of the target was observed, so the host's rate adaptation in this
  mode remains unobserved.
- During about 18 seconds of rapid scrolling in a terminal, the host's
  encoder log read a median average quantization parameter of 39.27 in the
  eight one-second samples in which it sent 30 or more pictures per second,
  against 16.00 in the six samples with 8 or fewer. The peak was 48.33. Six
  of the busy samples recorded no IDR, so the coarse pictures were not all
  recovery pictures. Around the end of the scrolling the figure fell over
  consecutive samples (48.33, 32.65, 19, 17, 16).
- After the momentum of a scroll ended, the text looked soft for about one
  second and then settled sharp. In that interval the client showed pictures
  within 65 ms of their first packet, with no decoder failure. Coarser
  encoding of rapidly changing text, followed by the wait for a clearer
  picture, is the likely explanation. It is not established: nothing recorded
  says which pictures were on screen when the text became legible again.

On one Mac mini running macOS 27.3 with an iPad Pro on iPadOS 27.3,
the host also accepted the single-picture offer over WireGuard through a
cellular hotspot, including on starts that never produced a usable picture.
The host reported 4:2:0, 30 fps and the same transmit range. Over WireGuard
on home Wi-Fi, the picture measured 2752 × 1984 for a 2752 × 1960 desktop
and 1696 × 2176 for 1682 × 2160 in portrait.

For an Internet connection the receiver expects one picture per update on a
single SSRC, in the plain RFC 7798 payload layouts described under
[One picture per update](#one-picture-per-update), and decodes access units
in RTP sequence order. It sends no LTRP acknowledgment for such a stream:
its acknowledgment confirms a stripe-zero DONL, and the stream carries none.
It accepts HEVC with `chroma_format_idc = 1` as well as 3. It also accepts an
answered canvas, and parameter sets, that exceed the display's backing size
by fewer than 64 pixels in width or height, and then shows the top left part
of the picture that has the display's size. The allowance is a client rule
for a host that rounds a single picture up, as observed above.

## Media transport

Each media direction uses its own 46-byte master key and salt: 32 bytes of key
and 14 bytes of salt. The interoperable SRTP and SRTCP profile uses AES-256-ICM
with HMAC-SHA1-80. Vicinia creates four independent libSRTP contexts (audio and
video, inbound and outbound) and uses a per-SSRC replay window of 1024 packets.

The media RTP header follows RFC 3550, including the usual sequence number,
timestamp, SSRC, marker, CSRC list, extension and padding fields. RTCP is
multiplexed with RTP on the UDP legs; the receiver uses the RTP/RTCP packet-type
range 192–223 in the second byte to distinguish RTCP. Authentication and replay
checks precede media processing. The packet-type check selects the libSRTP
operation. It does not establish that the datagram is genuine or that it
belongs to the current media offer.

A fresh offer carries fresh key material and viewer SSRCs. It starts a new media
generation, so packets and feedback state from the previous offer must not be
mixed with the new stream. The TCP connection can remain open across display
reconfiguration.

### Video

Video uses RTP payload type 100. The working Adaptive profile divides the canvas
into four horizontal stripes, each with its own SSRC. The stripe SSRCs form a
consecutive group; Vicinia identifies the group from received packets, using the
lowest SSRC in the selected run as stripe zero. The group can change across
offers. The viewer's own video SSRC is separate from these host SSRCs. In the
observed sessions the group did not change within an offer, including when the
Mac's screen was locked and unlocked.

Stripes belonging to one desktop update have the same RTP timestamp. Partial
updates are valid: a timestamp does not necessarily carry all four stripes.
Unchanged stripes retain their last valid image. The video timing used for rate
control is 24 kHz, rather than the conventional 90 kHz used for many RTP video
formats.

```mermaid
flowchart TD
    P[Authenticated RTP, payload type 100] --> G[Group by SSRC and timestamp]
    G --> N[Reassemble HEVC NAL units]
    N --> D[Order access units by global DONL]
    D --> Q[Shared HEVC decoder and reference state]
    D --> U[Register update members and determine finality]
    Q --> F[Commit final update when all its members are decoded]
    U --> F
    F --> C[Update desktop canvas]
    D -.->|Eligible stripe zero, LTRP enabled| ACK[RTCP reference acknowledgment]
```

HPSS uses HEVC RTP packetization similar to RFC 7798, with differences in the
placement of the decoding order number (DONL). The following payload layouts are
used after SRTP decryption. The two-byte NAL header is the ordinary HEVC header.

| Packet | RTP payload layout |
| --- | --- |
| Single NAL | `NAL header[2]`, `u16 DONL`, NAL body |
| Aggregation packet (type 48) | `NAL header[2]`, `u16 DONL`, repeated `u16 NAL_length, NAL[NAL_length]` |
| Fragmentation unit (type 49) | `NAL header[2]`, `u8 FU_header`, `u16 DONL`, fragment bytes |

Aggregation packets do not contain DOND bytes between aggregated NAL units in
this profile. Every fragmentation unit, including continuation fragments,
contains a DONL. For the FU header, bit 7 is the start flag, bit 6 is the end
flag, and the low six bits encode the original NAL unit type. To rebuild the
original NAL header, replace the six type bits of the payload header with that
original type; retain the other header bits. Strip the DONL before passing the
NAL unit to the decoder.

An RTP marker closes an access unit for one stripe, subject to packet sequence
continuity and complete NAL reconstruction. DONL is a 16-bit counter shared
across the stripe SSRCs. Observations show it advances by one for each picture,
in timestamp and stripe order, with no number consumed for an absent stripe.
A decoder must therefore receive access units in global DONL order, not simply
the order in which their RTP groups finish assembling. This matters because
the stripes share one decoder and decoded picture buffer (DPB).

For HEVC 4:4:4, the SPS reports `chroma_format_idc = 3`. The decoder should also
honor the coded dimensions and SPS conformance window. Vicinia uses visible
stripe heights when the SPS contains a conformance window, otherwise stacking
coded heights and clipping at the canvas bottom. That is a rendering rule for
its observed streams, not a separate HPSS wire field.

#### End of update

Three distinct boundaries matter when reconstructing a desktop update:

| Signal | Applies to |
| --- | --- |
| HEVC fragmentation-unit end bit | The reconstructed NAL unit |
| RTP marker | The stripe access unit, once its packets and NAL units are complete |
| HEVC tail bit `0x02` (End-of-Display or EOD) | The last picture of an observed desktop update in the supported profile |

An update may include more stripe pictures with the same timestamp after an
RTP marker, even if those pictures arrive much later.

In the observed HEVC profile, a VCL NAL unit carries an eight-byte tail in
its raw byte sequence payload (RBSP). The tail is read after reconstructing the
NAL unit, excluding the two-byte NAL header and removing HEVC emulation
prevention bytes. The tail offsets refer to the unescaped bytes, not to the
last eight bytes of an RTP packet or of the escaped NAL unit.

```text
T[0] | 00 00 | u16 vertical_origin | 00 00 | u8 flags
```

| Tail offset | Format | Value or meaning |
| --- | --- | --- |
| 0 | `u8` | Nonzero byte preceding the remaining tail fields; exact syntax unknown |
| 1, 2 | bytes[2] | Zero in the observed layout |
| 3, 4 | `u16` | Vertical origin of the coded stripe, in luma samples |
| 5, 6 | bytes[2] | Zero in the observed layout |
| 7 | `u8` | Flags |

The vertical origin is not the stripe index. For stripe `k`, numbered from
zero, and coded stripe height `H` from the applicable SPS
(`pic_height_in_luma_samples`), the observed relationship is:

```text
vertical_origin = k * H
```

The coded height is used here, before applying the conformance window or
clipping to the visible canvas. This is distinct from the visible stripe
height used in rendering.

| Stripe | Origin, H = 512 | Origin, H = 304 |
| ---: | --- | --- |
| 0 | `0x0000` (0) | `0x0000` (0) |
| 1 | `0x0200` (512) | `0x0130` (304) |
| 2 | `0x0400` (1024) | `0x0260` (608) |
| 3 | `0x0600` (1536) | `0x0390` (912) |

Both coded heights have been observed. The high byte of the origin alone
cannot be used to identify a stripe independently of the negotiated geometry.

| Flag mask | Observed association or interpretation |
| --- | --- |
| `0x02` | Interpreted as End-of-Display because it occurs on the final picture in the observed complete updates |
| `0x08` | Associated with the presence of VPS, SPS or PPS in the access unit |
| `0x10` | Set in all observed tails of this form; exact meaning unknown |

The observed flag values are `0x10`, `0x12`, `0x18` and `0x1A`. The association
of `0x08` with parameter sets does not make it a prerequisite for EOD.
The remaining flag bits and the complete syntax of this extension are not
established.

For example, the following schematic unescaped tail declares the end of an
update on stripe 3 with a coded stripe height of 512. `xx` stands for the
nonzero byte at offset 0.

```text
xx 00 00 06 00 00 00 12
```

The observed complete updates have one EOD declaration, on the last picture
in global DONL order for that timestamp. The last picture need not belong
to the bottom stripe. A partial update containing only stripes 0 and 1,
for example, can end on stripe 1.

```mermaid
sequenceDiagram
    participant H as Mac
    participant C as Client
    H-->>C: Timestamp t, stripe 0, DONL d, no EOD
    Note over C: Decode stripe 0, keep update open
    H-->>C: Timestamp t, stripe 1, DONL d+1, EOD
    Note over C: Final membership known
    Note over C: Commit when both pictures are decoded
    Note over C: Stripes 2 and 3 retain their previous images
```

These observations describe the supported profile, not a guarantee that every
HEVC stream or HPSS mode uses this layout. Vicinia currently interprets the
tail only for pictures with one VCL NAL unit. It checks the fixed bytes,
the supported flag pattern (including `0x10`) and the full origin against the
SSRC-derived stripe index and the current coded SPS height. A missing,
malformed or unsupported tail is not treated as an end declaration. The
original NAL bytes are passed unchanged to the decoder.

#### Desktop update finalization

The following describes Vicinia's receiver policy, rather than additional
wire fields. The receiver registers pictures in global DONL order, separately
from their asynchronous decoder completion.

At the start of a media generation, Vicinia observes EOD declarations without
using them to finalize partial updates. It can establish trust in the
declarations when an update is independently known to be complete (the last
stripe was submitted, or a newer timestamp was submitted in decode order),
all its members have valid tails, and exactly one declaration occurs on its
last member. The update must have been observed from its beginning, and no
invalid, missing or unsupported tail may have been encountered in the
generation.

Once established, a valid EOD declaration can finalize the membership of a
partial update without waiting for a newer timestamp. The last stripe and a
newer timestamp remain independent finalization boundaries. Finalization alone
does not make the desktop ready to display: the receiver waits until every
registered member has decoded successfully. Unchanged stripes retain their
previous valid images.

If a stream does not establish reliable declarations, Vicinia retains its
previous finalization rules. These include a short settle interval (5 ms after
the last submission, with no pending assembly or decode-order wait for that
timestamp). That heuristic can mistake a gap between pictures for the end of
an update. It is not used to finalize updates opened with EOD trust established.

If a declaration contradicts the observed membership, or the tail becomes
unusable, Vicinia revokes EOD trust for the remainder of that media generation.
An update already opened under the established policy remains protected from
the settle rule. It must reach an independent finalization boundary or be
abandoned. Subsequent updates can use the fallback rules. A late picture
following a premature declaration cannot undo a presentation that has already
occurred; revocation prevents further reliance on those declarations.

Vicinia uses a one-second safety horizon for a protected update, measured
from the recorded time associated with its first submitted picture. Buffered
packets replayed at stream startup can consume part of that interval before
actual submission. If the horizon expires while final membership is still
unknown, the update is abandoned through the existing random-access recovery
path, rather than displayed incomplete. This is a client safety limit, not a
protocol timeout or a guarantee of recovery within one second. It does not
apply to an update that is already final and awaiting decoder completion.

```mermaid
flowchart TD
    O[Observing: use fallback rules] -->|Independently verified complete update| E[Established: use EOD]
    E -->|Contradiction or unusable tail| R[Revoked: no further EOD trust]
    R -->|After resolving the protected update| L[Fallback for subsequent updates]
    E -->|Stream or decoder generation reset| O
    R -->|Stream or decoder generation reset| O
    L -->|Stream or decoder generation reset| O
```

When a compressed picture is irrecoverably lost, Vicinia requests a fresh
random-access picture and does not decode dependent pictures until the stream
is realigned. The IRAP NAL types used by its recovery path are 16 through 21.

A stream can also reach the client without its random-access picture. In two
sessions over a VPN and a cellular hotspot, made with a measurement build
whose offer lowered one bitrate entry to 6,000,000, the first video packets
the client received belonged to the third stripe and no random-access picture
followed. The client, which at the time requested one only after a loss,
decoded nothing and gave up after four seconds. Whether the host had sent an
initial picture that did not arrive is not established. Vicinia now makes the
same request when dependent pictures arrive at the start of a stream and no
random-access picture has arrived 250 ms after the first of them. The wait
covers a random-access picture that is still being assembled or was overtaken
by a smaller picture. The request is repeated and bounded like any other
recovery. The wait and the bounds are client choices. In the macOS 27.2.1
Internet session described above, the stream began with 40 dependent
pictures. The first random-access picture arrived 1.34 s after the request.

On the 27.3 hotspot path, a failed start showed 84 packets missing and
then zero within the observed sequence range. Fragments arrived after
assembly had closed. A final loss count of zero does not establish that a
complete picture was available in time. On both host versions the media
service logged early requests being discarded and generated about one
random-access picture per second under repeated requests. The precise
throttle is unknown.

During initial Internet acquisition Vicinia allows 100 ms for a sequence
gap to fill and holds later pictures behind the incomplete one. The first picture in the queue
proceeds as soon as it is complete. Once a random-access picture goes to
the decoder, the usual 20 ms wait applies. The first recovery request
allows up to six seconds for recovery, subject to a seven-second limit
from the first accepted answer through presentation. A new offer cannot
restart that clock. Silence retains the four-second transition timeout.
These limits are client policy.

In ten starts on the 27.3 hotspot path, five needed recovery and all ten
reached the desktop. One recovery took 4.29 s. In another, 17 packets
arrived too late for the initial wait. During a separate six-minute
session over WireGuard on home Wi-Fi, six of fourteen recoveries took
1.26–4.46 s. The observations do not locate the loss or isolate an OS effect.

The same request takes up a stream that the client has stopped decoding.
While its window is in the background, Vicinia keeps the session for up to 25
seconds: it drops the video packets it receives, releases its decoder and
sends no reference acknowledgment and no recovery request. On return it
builds a decoder from the parameter sets it kept and makes one recovery
request. In sessions on a local network with one Mac running macOS 27.2.1,
the control connection and the media streams stayed up across such pauses of
up to 23.7 s, and a random-access picture arrived 20 to 69 ms after the
request. On the 27.3 pair over a local network, the same session resumed
after pauses of 9.5 and 18.9 s with fresh pictures 21–51 ms after the
request. The 25 seconds are a client choice; how long the host would tolerate
such a pause is not established.

The observed EOD behavior allows coherent incremental updates without adding
a presentation buffer. It does not establish a fixed frame rate: source
picture production, decode completion, desktop commits and local display
refresh are separate events. In particular, a high-refresh-rate client
display does not imply a matching host video rate. Cursor and viewport redraws
can occur without new video pictures. Differences in the host's stripe update
cadence, including on the lock screen, remain incompletely understood.

One cadence was observed with four stripes on one Mac running macOS 27.2.1
and one canvas size (2752 × 2024). After a change on the virtual display,
however small, the host kept sending updates that carried all four stripes,
about 40 per second, for roughly 10 to 15 seconds, and only then went quiet.
On an otherwise static page this recurred about once a minute. A desktop that
looks still is therefore quiet only part of the time, and a client that idles
its display loop between updates saves work only in those intervals. The
purpose of these follow-up updates and the cause of the recurrence are not
established.

On one Mac running macOS 27.3, a window that kept animating sent 15 to 30
updates per second to the client even while another window covered it
completely, so the picture on the client did not change. In that case the
desktop looked still on the client and was not a quiet one.

#### One picture per update

The host can also send the desktop as one picture per update. This was observed
with an experimental receiver that is not part of the Vicinia source and that
offered mode 7 with field 6 set to 1. Vicinia's Internet mode receives a stream
of this structure, which it asks for in mode 5 (see
[Connection modes](#connection-modes)); what was recorded of that mode's
stream is reported there. The observations come from one Mac running macOS 27.2.1, one iPad
Pro and one canvas size (2752 × 2024).

What the stream looked like when the offer asked for one picture (field 6
set to 1):

- All video arrived on a single SSRC, as full-canvas HEVC 4:4:4 pictures that
  the iPad's hardware decoder accepted without failures.
- The payloads were plain RFC 7798. The single NAL, aggregation and
  fragmentation layouts carry no DONL: the two DONL bytes of the stripe
  layouts are absent. The receiver decoded access units in RTP sequence order.
- The LTRP acknowledgment carried the picture's 32-bit RTP timestamp in the
  slot that holds the DONL in a stripe stream, one acknowledgment per picture.
  Static text was sharp in these sessions. No session ran without
  acknowledgments in this mode, so their effect was not isolated.
- After two seconds of injected loss, one recovery request brought the
  picture back in 34 ms.
- The SSRC did not change when the Mac's screen was locked and unlocked.

Differences from four stripes in the same sessions:

- On a static desktop the host sent about one isolated picture per second.
- On a 60 Hz workload it delivered 57.6 updates per second, against 60.0 with
  four stripes, in one controlled pair of sessions.
- Arrival-to-presentation latency, decode time and memory use showed no
  measurable difference.
- Lock-screen bands were visible with four stripes. They were not noticed in
  one exposure of a few seconds with one picture per update, which is too
  short to conclude anything.

Not established: whether the answer names the video SSRC in this mode,
whether the end-of-update tail is present, the behavior at other canvas
sizes, after a rotation or a resize, and why the two modes differ in cadence.
The experimental receiver was also not dependable on a static desktop: the
isolated pictures were drawn, but the system reported no presentation time
for them and the receiver's stall detection ended the session. That is a
limitation of that receiver, not a protocol finding. Vicinia counts an update
that was drawn and reported without a presentation time as shown, both for
its stall detection and for the first picture of a stream.

### Audio

Audio uses RTP payload type 101. Each packet contains one raw MPEG-4 AAC-ELD
access unit, without RFC 3640 AU headers. The observed format is:

| Property | Value |
| --- | --- |
| Codec | AAC Enhanced Low Delay with SBR |
| Sample rate | 48,000 Hz |
| Channels | 2 |
| Samples per channel per access unit | 480 |
| Packet duration | 10 ms |
| AudioSpecificConfig | `f8 e6 51 32 e0 00` |

The access units do not need ADTS headers. Silence can arrive as ordinary
four-byte access units. The 480-sample framing matters when setting up a decoder.

With one Mac running macOS 27.3, the host kept sending audio packets while
the Mac made no sound. With the system AAC-ELD decoder, the four-byte unit
decoded to samples that are exactly zero, and after a sound the decoded output
was exactly zero by the fourth such unit. In that observation silence could
be told from sound on the decoded samples; other hosts and decoders were not
checked.
Whether the host ever stops the audio stream during a long silence is not
established.

Audio is requested in the offer using field 4 of the audio description. The
value 24,191 requests the native audio bitrate configuration; the host chooses
an AAC-ELD tier. A value of 1,000 is below the lowest tier floor in the observed
configuration and suppresses host audio. The audio section remains present in
the offer in either case. No native in-session audio enable/disable command has
been established by this implementation. Local playback and mute affect output
on the device. Changing either does not send an in-session host audio command.

### Media feedback

Both media legs carry protected RTCP. The working receiver sends the following
feedback; intervals are those implemented by Vicinia rather than independently
established protocol timing requirements.

| Message | Leg | Interval or trigger |
| --- | --- | --- |
| RTP keepalive, PT 101 | Audio | Every 500 ms |
| RTCP RR, PT 201 | Video | Every 500 ms, one report block per stripe once the stripe group is known |
| Empty RTCP SR, PT 200 | Video | Every 5 seconds, with RR |
| RTCP RR, PT 201 | Audio | About once per second |
| RTCP APP `RCTL`, PT 204 | Video | Every 50 ms once video timestamps are available |
| RTCP APP LTRP acknowledgment, PT 204 | Video | When negotiated and an eligible picture is available |
| RR + FIR + PLI + legacy FIR | Video | Recovery after irrecoverable loss, or at a stream that begins without a random-access picture; rate-limited |

The outgoing audio keepalive has RTP payload `00 68 34 00`, its own viewer
SSRC, a sequence number incremented by one and a timestamp incremented by 480
for each keepalive. It is sent even when incoming audio is suppressed. The
host's media service logged an unknown-payload-type error for each keepalive
it received; no effect on the session was observed, and whether the host
needs the keepalive is not established.

#### Receiver reports

Vicinia fills each report block from its own reception statistics for that
source, as RFC 3550 describes them: the fraction lost since the previous
report, the cumulative number of packets lost (24 bits), the extended highest
sequence number, the interarrival jitter, the middle 32 bits of the last
sender-report NTP timestamp (LSR) and the delay since that report (DLSR).

- Every authenticated RTP packet of a source counts once. Statistics are
  taken after SRTP authentication and the replay window, so a repeated
  datagram neither inflates the count nor hides a later loss. A late packet
  fills the gap it left.
- Jitter uses the 24 kHz clock for video and 48 kHz for audio. It is sampled
  once per RTP timestamp, at the first packet in sequence order: the packets
  of one picture share a timestamp and arrive as a burst, so the spacing
  inside a picture is not path jitter.
- Statistics start afresh with every offer.
- The video report has one block per stripe SSRC, in SSRC order. The audio
  report has one block for the host's audio source.
- The receiver report that leads a recovery request carries the same blocks
  as a periodic report, and consumes the same loss interval.

The first video report of each offer is an exception. Vicinia starts its
feedback before the stripe group is known, so that report has no blocks:
`80 C9 00 01` followed by the viewer's SSRC. This is a valid RFC 3550 packet.
The audio report has the same form until the host's audio source is heard.

Observed on the host (macOS 27.2.1, media service log):

- The log shows one reading per video receiver report, and it matches the
  first block, which is stripe zero. A loss confined to another stripe did
  not appear there. Whether the host uses the other blocks is unknown.
- The first reading of every session examined was implausible, for example
  a fraction of 118 with millions of packets lost, and the next one, half a
  second later, was sane. This coincides with the blockless first report.
  The cause is not established, and no effect on the session was seen.
- The loss figure in the host's own rate-control lines did not follow the
  first report block: it reached 30 % while that block reported zero.

Loss in these sessions was injected at the client by discarding received
datagrams before authentication. The reports therefore show injected loss,
not network loss.

RTCP sender reports correlate the audio and video RTP clocks to NTP time. This
allows the receiver to align playback without assuming that the two RTP clocks
share the same origin. Host video sender reports are observed on stripe zero.
Vicinia uses a sender report for clock correlation only for its selected SSRC
and current offer. An all-zero NTP time cannot anchor correlation. The
receiver clears that clock anchor rather than interpreting zero as an actual
shared time.

#### Rate control

The `RCTL` message is a standalone RTCP APP packet of 32 bytes before SRTCP
protection. The following is the format emitted by Vicinia:

| Offset | Format | Value or meaning |
| --- | --- | --- |
| 0 | `u8` | `0x80` (RTCP version 2, subtype 0) |
| 1 | `u8` | 204 (APP) |
| 2 | `u16` | 7 (length in 32-bit words minus one) |
| 4 | `u32` | Viewer's video SSRC |
| 8 | bytes[4] | ASCII `RCTL` |
| 12 | `u8` | `0x85` |
| 13 | `u8` | 0 |
| 14 | `u16` | 4 |
| 16 | `u16` | Echo: `(rtp_timestamp >> 8) & 0xFFFF` of the newest update |
| 18 | `u32` | 0 |
| 22 | `u16` | Hold time: milliseconds since the echoed update's first packet arrived |
| 24 | `u16` | Local clock in 1/1024-second units, modulo 65536 |
| 26 | `u16` | Estimated relative delay in 1/8192-second units |
| 28 | `u16` | High four bits: loss burst, at most 15. Low twelve bits: received packet count modulo 4096 |
| 30 | `u16` | Bandwidth in kbit/s (60,000 in Vicinia) |

The stripes of one update share an RTP timestamp, so Vicinia keeps one
feedback state for the whole stripe group. The rules below are client
behavior. How the host interprets each field is not established, except
where [Observed host rate control](#observed-host-rate-control) says so.

- **Echo, hold and count** describe one instant: the arrival of the first
  packet of the newest update, on whichever stripe it comes. "Newer" is a
  signed 32-bit comparison of timestamps, so the order holds across the
  timestamp wrap. The rest of that update, and a late packet of an older one,
  are counted but move none of the three. The count is the number of video
  packets of the stripe group received before that first packet, starting
  when the group is identified.
- **Relative delay** is sampled once per update, at that same packet. The
  estimator compares elapsed arrival time with elapsed RTP time on the 24 kHz
  clock, and reports the difference between a short and a long moving average
  of that lag. It estimates queueing delay, not absolute one-way latency.
  Because partial updates are valid, sampling on stripe zero alone would skip
  every update that has no stripe-zero picture; in one observed session 43 %
  of the updates had none.
- **Loss burst** is the longest run of consecutive sequence numbers that
  went missing in any one stripe SSRC since the previous report, saturated
  at 15. Each SSRC has its own sequence space, so the report takes the
  maximum across the group, not a sum. A run counts once it has stayed
  missing for the 20 ms Vicinia allows a sequence gap to fill, and is
  reported once. A late packet shrinks or splits its run.
- **Bandwidth** is the constant 60,000. Vicinia runs no bandwidth estimator
  and does not vary this field.
- The state is reset with every offer.

#### Observed host rate control

These observations come from the log of the Mac's media service
(`avconferenced`) during four-stripe sessions between one Mac running
macOS 27.2.1 and one iPad Pro on a local network. They describe that
configuration only.

- The host configured the video stream with a bitrate range of 20 to
  60 Mbit/s and rate adaptation enabled.
- The host logged the bandwidth field as its remote bandwidth estimate:
  60,000 kbit/s in every sample.
- At the start of each stream the encoder target rose in steps from 20,771
  to 58,448 kbit/s within two seconds (through 24,080, 27,915, 32,362,
  37,517, 43,493 and 50,421, not always all of them). It then stayed at
  58,448 for the rest of every observed stream. A resize of the desktop
  starts a new stream and a new ramp.
- The target is not the bitrate sent. On a static desktop the encoder
  produced nothing for seconds at a time. The client received between 0.75
  and 57 Mbit/s on average, depending on content.
- The target did not move when two seconds of loss were injected, although
  the host's own uplink loss figure for that interval read between 24 % and
  52 %.
- The target did not move after loss bursts were reported. Sixteen reports
  with values from 3 to 15 were sent over four sessions. The only bitrate
  changes that followed were the start-up ramps of new streams after two
  resizes. The log has no line showing the burst value the host read, so
  its reception is not confirmed.
- The host's delay figure tracked the delay field (6 ms against 6.57 ms at
  the end of one session).
- The host logged that it discards a keyframe request made too soon. The
  interval it applies is not established. Recovery after the injected loss
  took between 30 ms and 1.3 s, depending on the content on screen.

Before Vicinia latched echo, hold and count at the first packet of an update,
the host's loss figure read above zero in 5 and 7 of 29 clean five-second
samples (at most 1.15 %) in two sessions in which the client itself lost
practically nothing outside the injected loss. With the latching it read zero
in all 29 clean samples of one session, and the host's round-trip figure had
a median of 7 ms against 12 to 13 ms. That is one session per configuration,
and the network path of the earlier sessions was not recorded. The cause is
not established.

In those LAN sessions the target stayed constant after the initial ramp.
All loss was injected at the client and delay stayed low.

On a routed VPN path with the same host OS and four HEVC stripes, the
encoder target fell from 37,517 to 20,771 kbit/s while the reported remote
bandwidth stayed at 60,000 kbit/s. Which inputs triggered the change is
unknown.

The video offer also affected the initial encoder setting. In mode 7 at
2752 × 2024, changing nested field 2 from 60,000,000 to 6,000,000 in the
field-9 entry whose field 3 is 262144 changed both the logged transmit
maximum and the encoder's initial average bitrate setting to 6,000,000
bit/s. The logged minimum remained 20,000,000 bit/s. The host retained
four stripes and 4:4:4. Neither lower-rate stream reached first display,
so sustained throughput and picture quality at that setting are unknown.

#### Long-term reference picture acknowledgments

When the first video answer enables LTRP (protobuf field 5.7 is nonzero) and the
stream uses HEVC, the client sends a dedicated reference acknowledgment. This is
not a receiver report, a picture-loss indication or an acknowledgment of every
RTP packet.

The acknowledgment is a standalone, 16-byte RTCP APP packet:

| Offset | Format | Value or meaning |
| --- | --- | --- |
| 0 | `u8` | `0x80` |
| 1 | `u8` | 204 (`0xCC`, APP) |
| 2 | `u16` | 3 |
| 4 | `u32` | Viewer's video SSRC |
| 8 | `u32` | 5 (numeric value in the APP name slot) |
| 12 | `u32` | Confirmed 16-bit DONL, zero-extended |

For example, with viewer SSRC `0x57205E90` and DONL `0x1234`, the plaintext
packet is:

```text
80 cc 00 03 57 20 5e 90 00 00 00 05 00 00 12 34
```

The client sends it on the video UDP leg after SRTCP protection. Vicinia confirms
the newest stripe-zero access unit handed to the decoder in decode order, after
random access has been established. It sends at most one confirmation per
processing batch. It does not wait for display presentation, and it does not
confirm units withheld from the decoder. A pending confirmation is discarded
on loss, reset or a return to waiting for random access.

The acknowledgment is inactive when the video flag is absent, disabled or
unparseable, or when a new offer has not yet been accepted. This behavior avoids
assuming LTRP support from the client's own offer. The precise host-side
reference selection and quality-control algorithms remain unknown.

## Remote input and cursor

Keyboard input uses the ordinary eight-byte RFB KeyEvent:

```text
04 | u8 down | u16 0 | u32 keysym
```

Pointer input uses an additional Apple wrapper even after control encryption has
been enabled. The inner block is encrypted using AES-128-ECB with the current
unwrapped record key:

```text
00 00 00 00 00 00 00 00 00 00 ff
u8 buttons | u16 x | u16 y
```

The 18-byte outer message is carried inside the encrypted control record.

```text
u8 0x10 | u8 flags | bytes[16] encrypted_pointer_block
```

| Flags bits | Meaning in Vicinia |
| --- | --- |
| 0 | Set when the message declares a click count explicitly |
| 1–3 | Explicit count, 1–7 when bit 0 is set |
| 4–7 | Emitted as zero. Their full semantics are unknown. |

For a count from 1 through 7, Vicinia encodes
`flags = 0x01 | (click_count << 1)`.

| Flags | Meaning |
| --- | --- |
| `0x00` | Click count undeclared |
| `0x03` | Explicit single click |
| `0x05` | Explicit double click |
| `0x07` | Explicit triple click |
| `0x09` | Explicit count 4 |
| `0x0B` | Explicit count 5 |
| `0x0D` | Explicit count 6 |
| `0x0F` | Explicit count 7 |

Vicinia uses explicit counts for supported primary-touch presses. The matching
release repeats the press's declaration. Each independent long-press drag
starts with count 1. Intentional double and triple taps use counts 2 and 3
on their respective press and release pairs. Ordinary pointer movement, drag
motion, legacy wheel pulses and other pointer modalities use `0x00` in
ordinary operation.

The flags byte leaves the nested 16-byte AES-128-ECB block and the surrounding
control-record framing unchanged. Apple's button mask orders the first three
bits as left, right, middle. RFB orders them as left, middle, right, so bits 1
and 2 are exchanged. The `x` and `y` fields are big-endian host backing
coordinates. Vicinia emits the inner bytes shown above, with the first ten
bytes zero and the next byte `0xFF`. The complete semantics of those bytes,
including any host interpretation related to timing, are unknown.

Literal wire tests cover the flags values and the matching releases. Physical
interoperability on macOS 27.2.1 was observed for consecutive primary-touch
drags, independent taps at the same pointer position, and intentional double
and triple taps. Counts 4–7 have wire-test coverage. Prior interoperability
research suggests that the host may infer repeat clicks for undeclared events.
The host's full click-count reconstruction and its behavior across other
modalities and macOS versions remain unverified.

### Text and character keys

The key path has no message for a string. Text reaches the Mac one KeyEvent
pair (down, then up) per character, and the keysym says which character:

| Character | Keysym |
| --- | --- |
| U+0020–U+007E and U+00A0–U+00FF | The code point itself |
| Any other character of the Basic Multilingual Plane | `0x01000000` + the UTF-16 code unit |
| A character beyond the Basic Multilingual Plane | Two KeyEvent pairs, one for each UTF-16 surrogate unit, as `0x01000000` + the unit |
| Return, Tab, Backspace, Escape | `0xff0d`, `0xff09`, `0xff08`, `0xff1b` |

The host handles a character keysym in one of two ways:

- If the Mac's active keyboard layout has a key for the character, the host
  presses that key with the Shift and Option the layout needs. These replace
  the client's own Shift and Option unless Command is held. A capital letter
  therefore needs no Shift from the client, and a character sent while the
  client holds Option is typed as that character, not as an Option
  combination.
- Otherwise the host enters the character directly: the application receives
  a key event that carries the character and no layout key (key code 0).
  While the Mac has secure keyboard input on, as in a password field, the
  host does not enter such characters; only characters of the active layout
  are typed there.

While Command is held, the host presses the layout key of the character and
keeps the client's modifiers as they are.

One consequence concerns Control without Command. Shift comes from the
character, so Control–Shift–A has to be sent as the capital `A` (`0x41`).
Sent as `a` (`0x61`) with the Shift keysym held, it arrives as Control–A.

Keys that type no character use the keysyms below. The last column is the
macOS virtual key code that the receiving application reported.

| Key | Keysym | Key code observed |
| --- | --- | --- |
| Home, End | `0xff50`, `0xff57` | 115, 119 |
| Page Up, Page Down | `0xff55`, `0xff56` | 116, 121 |
| Forward Delete | `0xffff` | 117 |
| Keypad Enter | `0xff8d` | 76 |
| Clear (keypad) | `0xff0b` | 71 |
| F1–F20 | `0xffbe`–`0xffd1` | F5 96, F6 97, F16 106 |

#### Key repeat

The host does not repeat a held key: between a key-down and its key-up it
produces one key event. A client that wants a held key to repeat sends
further key-downs of the same keysym, without a key-up in between. The host
marks each of them as an automatic repeat, and the Mac then treats the key as
one held on its own keyboard. The standard text view, for example, enters a
held letter once and repeats a held hyphen, as it does for the Mac's keyboard.

#### What Vicinia sends

Text from the system keyboard is composed first (a letter followed by a
combining accent becomes the single accented character where one exists) and
then sent one character at a time, as above. A physical key that types a
character is sent as that character: the one the keyboard layout of the
iPhone or iPad produces with the modifiers held, or, in a Command or Control
shortcut, the one it produces without them. The modifiers of Vicinia's
keyboard accessory count with those of the keyboard. When Shift is in effect
without Command and the character does not carry it yet (Shift comes from the
accessory, or Control is held), a letter is sent as its capital. An accent
key that waits for a letter (a dead key) sends nothing by itself, and the
next key is sent as the accented character it completes. When the two do not
combine, the accent and the character are sent one after the other.

A physical key held down repeats after 0.5 s, then every 1/15 s, as further
key-downs of its keysym. Modifier keys do not repeat, one key repeats at a
time, and a repeat is skipped while earlier input is still waiting to be
sent, so repeats never queue up behind a slow connection.

Vicinia does not send Caps Lock: the capital letters it produces are sent as
characters. It does not send the Fn or Globe key either.

| Finding | Basis |
| --- | --- |
| The keysym forms, the two ways the host enters a character, the replacement of Shift and Option, the secure-input rule, the keysyms of the keys that type nothing, and the absence of a repeat in the host | Static inspection of the Screen Sharing host of macOS 27.3. Other macOS releases are unverified. |
| ASCII with programming symbols, accented Latin letters, and other characters of the Basic Multilingual Plane (€, typographic quotes and dashes, ł, Greek, Chinese, Japanese, symbols) arrive unchanged | An iPad session with a Mac running macOS 27.3 with the U.S. keyboard layout. The text was read back from a standard text view and from a text field of the system browser engine. 250 characters delivered at once arrived complete and in order in under one second. |
| Characters beyond the Basic Multilingual Plane (an emoji, a mathematical letter) arrive as one character each | The same session, in the standard text view and in the browser-engine text field. Other applications are unverified. |
| The secure-input rule | The same session, in a password field: `abc123` was entered; of `ał€b`, the `ł` was not. |
| Control–Shift–letter | The same session: the capital arrived as Control–Shift–A and moved the selection; the small letter with Shift held arrived as Control–A. |
| Key repeat | The same session: 18 key-downs in 1.6 s, 17 of them marked as repeats by the Mac, 65–68 ms apart after the first 530 ms. |
| Keys that type nothing; Command shortcuts (select all, copy, cut, paste, undo, redo, save, application switcher, Spotlight); Option–Left; Shift–Left | The same session. |
| A physical keyboard | A Bluetooth keyboard with an Italian layout on the same iPad: accented letters, symbols typed with Option (`~ € { } [ ] @ #`), dead accents, Caps Lock, Command shortcuts, Option–Left, Shift–Left, F5, Forward Delete and key repeat reached the Mac as described. iPadOS did not pass Fn with an arrow key to the app. Other keyboards and layouts, and the iPhone, are unverified. |
| The keysyms Vicinia sends | Automated tests of the text conversion, of the physical-key mapping and of the repeat, including the encoded KeyEvent messages received by a simulated host. |
| A physical keyboard together with the keyboard accessory; an accent key followed by a key it does not combine with | The same Bluetooth keyboard and iPad with a Mac running macOS 27.3: Shift, Command and Control of the accessory with a letter key, Control of the accessory with Shift of the keyboard (Control–Shift–A), and a dead acute accent followed by `x`, which arrived as `´x`. The iPhone is unverified. |

### Keyboard modifiers

Modifier keys use the same KeyEvent as every other key. The message carries
only the keysym and the down flag, and the pointer message has no modifier
field. A modified keystroke, click or drag is therefore expressed only by the
order of the events: the modifier goes down before the action and up after it.

The keysym names come from X11, but the Mac decides what each keysym means.
X11 does not bind Alt, Meta and Super to particular physical keys, and many
clients send Alt for the key labeled Option or Alt. The macOS Screen Sharing
host does not follow that convention. On macOS 27.2.1, it interprets the
modifier keysyms as follows:

| X11 keysym | Value | Native macOS interpretation |
| --- | --- | --- |
| Shift_L / Shift_R | `0xffe1` / `0xffe2` | Left / Right Shift |
| Control_L / Control_R | `0xffe3` / `0xffe4` | Left / Right Control |
| Meta_L / Meta_R | `0xffe7` / `0xffe8` | Left / Right Option |
| Alt_L / Alt_R | `0xffe9` / `0xffea` | Left / Right Command |
| Super_L / Super_R | `0xffeb` / `0xffec` | Left / Right Command |

A client that sends Alt_L for Option therefore produces Command on the Mac.
The message is well formed and the host accepts it, but the action changes:
Option–Left Arrow moves to the beginning of the line instead of to the
previous word, and an Option-drag in Finder moves an item instead of copying
it.

This separates two questions. Protocol encoding is the client's
responsibility: which keysym it sends, and in which order. Interpretation
belongs to the host, which maps each keysym to a macOS key, and may differ
between macOS releases. A wire test can establish the first but not the
second.

Vicinia 2.1 sends Meta_L and Meta_R for Option and Super_L and Super_R for
Command, from both the keyboard accessory and a physical keyboard. Shift and
Control use their usual keysyms, and left and right keys keep distinct
keysyms. Vicinia 2.0 sends Alt_L and Alt_R for the Option keys of a physical
keyboard, which the host interprets as Command.

#### Ordering around keys and pointer actions

Vicinia sends a modifier's key-down before the first event of the action it
modifies, and its key-up after the action's last event. Several modifiers go
down in a fixed order and up in the reverse order. Option–Left Arrow followed
by Command–Left Arrow is sent as:

```text
KeyEvent down 0xffe7 | KeyEvent down 0xff51 | KeyEvent up 0xff51 | KeyEvent up 0xffe7
KeyEvent down 0xffeb | KeyEvent down 0xff51 | KeyEvent up 0xff51 | KeyEvent up 0xffeb
```

A modifier stays down for the whole of a click or drag. For a drag, it goes
down before the button press, remains down through every movement event and
goes up only after the button release:

```mermaid
sequenceDiagram
    participant C as Client
    participant M as Mac
    C->>M: KeyEvent down Meta_L (0xffe7)
    C->>M: Pointer event, left button pressed
    loop While dragging
        C->>M: Pointer event, left button held, new position
    end
    C->>M: Pointer event, buttons released
    C->>M: KeyEvent up Meta_L (0xffe7)
```

The following are Vicinia's client policies, not host requirements:

- Pointer movement alone does not send a modifier.
- An accessory arrow that repeats while held is sent as separate down and up
  pairs. The key is never left down on the Mac, so a lost release cannot
  leave a key down.
- When the keyboard accessory and a physical key hold the same modifier, the
  Mac receives one key-down and one key-up.
- When input is reset, for example after a loss of focus or during input
  recovery, Vicinia first releases any pressed button and then sends a key-up
  for every key it holds, in reverse order.

The evidence behind these statements differs:

| Finding | Basis |
| --- | --- |
| The interpretation of each keysym in the table above | Static inspection of the keyboard mapping in the Screen Sharing host of macOS 27.2.1. Other macOS releases are unverified. |
| The keysyms Vicinia sends and their order, including modified keystrokes and drags | Automated tests that check the encoded KeyEvent and pointer messages received by a simulated host. |
| Option, Command, Shift and Control from the keyboard accessory | Physical interoperability from an iPad and an iPhone with a Mac running macOS 27.2.1, including Option–Left and Command–Left Arrow, same-volume Finder copies with an Option-drag in Direct and Trackpad modes, Command shortcuts, Shift selection and Control-click. |
| Option on a physical keyboard | Physical interoperability from a Bluetooth keyboard on an iPad with a Mac running macOS 27.3: Option–Left moved the insertion point by one word. |
| Shift_L, Control_L, Meta_L, Meta_R and Super_L on macOS 27.3 | The modifier state reported to the receiving application in an iPad session with a Mac running macOS 27.3: Shift, Control, Option, Option and Command. |

### Precision scrolling

Vicinia sends native `0x17` for continuous touch or supported trackpad
scrolling when the current host connection declares that type in the
[ServerInit name](#client-initialization). With no declaration for `0x17`,
continuous scrolling uses legacy wheel pulses. A discrete mouse wheel always
uses legacy pulses. Each pulse sets and then clears a wheel bit in a pair of
undeclared `0x10` pointer events while preserving held buttons. Vicinia uses
bits `0x20` and `0x40` for positive and negative horizontal displacements
and `0x08` and `0x10` for positive and negative vertical displacements.
Host handling of all legacy directions on every configuration is unverified.
Locally generated momentum uses the precision form only.

Precision scroll messages travel inside the encrypted control record without
the additional pointer AES block. All multibyte fields are big-endian. Offsets
below count from the opcode and lengths exclude the surrounding record.

| Offset | Type | Field |
| --- | --- | --- |
| 0 | `u8` | Opcode `0x17` |
| 1 | `u8` | Zero in Vicinia. Full meaning unknown. |
| 2 | `u16` | Number of bytes after this field, including version and subtype |
| 4 | `u16` | Version `1` |
| 6 | `u16` | Subtype `11` (scroll-wheel) or `8` (gesture-scroll) |

A nonzero continuous gesture step emits subtype 11 followed by subtype 8,
with the same scroll phase and position. Both forms carry displacement in
remote logical points or a value derived from those points. Vicinia preserves
the sign of the input translation, with positive horizontal displacement to
the right and positive vertical displacement down in view coordinates. The
event location uses host backing coordinates, independently of the delta
units. The line conversion is Vicinia's encoding convention. The format does
not establish how much content a host application will move.

**Subtype 11 (scroll-wheel)** has length field `0x0036` and is 58 bytes in
total.

| Offset | Type | Field |
| --- | --- | --- |
| 8, 10, 12 | `i16` each | Whole lines in x, y, z order. z is zero. |
| 14, 18, 22 | `i32` each | Signed 16.16 lines in x, y, z order. z is zero. |
| 26, 30, 34 | `i32` each | Whole logical points in x, y, z order. z is zero. |
| 38 | `u32` | Scroll phase, zero during momentum |
| 42 | `u32` | Momentum phase, zero during the gesture |
| 46 | `u32` | Count field, emitted as zero |
| 50 | `u32` | Flags, emitted as `0x00000002` for continuous scrolling |
| 54, 56 | `u16` each | Pointer x, y in backing coordinates |

Vicinia rounds logical points to whole points for this subtype. It carries
fractional remainder between steps. Dividing the encoded whole points by ten
gives the line displacement. For the two line fields, it rounds the line
displacement and the displacement multiplied by 65,536, respectively.
Rounding is to nearest, with ties away from zero. The signed integer fields
use two's complement. The meaning of other count or flags values is unknown.

**Subtype 8 (gesture-scroll)** has length field `0x0020` and is 36 bytes in
total.

| Offset | Type | Field |
| --- | --- | --- |
| 8, 12 | `float32` each | Horizontal and vertical signed displacement in logical points, IEEE 754 |
| 16, 20 | `u32` each | Zero in Vicinia. Full meaning unknown. |
| 24 | `u32` | Scroll phase |
| 28 | `u32` | Zero in Vicinia. Full meaning unknown. |
| 32, 34 | `u16` each | Pointer x, y in backing coordinates |

Subtype 8 carries fractional displacement in its float fields. Scroll phase
values are `1` began, `2` changed, `4` ended and `8` cancelled. An end
or cancellation of an open gesture uses a zero-displacement pair. Momentum
steps use subtype 11 alone with scroll phase zero and momentum phase `1`
began, `2` changed or `3` ended. Momentum end has zero displacement. Vicinia
computes its own momentum steps. Neither subtype sends a timestamp.

This example encodes a gesture begin of `(+8.25, -15.25)` logical points at
backing position `(300, 200)` with no previous fractional remainder. The
subtype 11 delta rounds to `(+8, -15)` whole points. The subtype 8 delta
retains the fractional values.

```text
17 00 00 36 00 01 00 0B
00 01 FF FE 00 00
00 00 CC CD FF FE 80 00 00 00 00 00
00 00 00 08 FF FF FF F1 00 00 00 00
00 00 00 01 00 00 00 00 00 00 00 00 00 00 00 02
01 2C 00 C8

17 00 00 20 00 01 00 08
41 04 00 00 C1 74 00 00
00 00 00 00 00 00 00 00 00 00 00 01 00 00 00 00
01 2C 00 C8
```

### Cursor shapes

With the cursor excluded from the video, the server supplies cursor shapes in
encoding 1104. The rectangle header's `x` and `y` are the hotspot and its width
and height are the cursor dimensions. The body is:

```text
u32 cache_id | u32 compressed_length | bytes[compressed_length]
```

A zero compressed length selects a cached cursor by ID. A nonzero length stores
and selects a new cursor. For a cursor of width `w` and height `h`, the zlib
payload expands to `5*w*h` bytes: four bytes per pixel in BGRA order followed
by a separate `w*h` byte alpha plane. The latter replaces the alpha byte in
each BGRA pixel. Vicinia bounds the cache and retains its current selection
when a zero-length select names an ID it no longer has. The cache policy is
local to the receiver.

Encoding 1109 contains the host keyboard status:

```text
u16 version (1) | u32 flags | u16 source_length | UTF-8 source
```

Bit 0 of the flags indicates secure keyboard input. Other flag meanings have
not been established here.

## Clipboard

HPSS has a pasteboard exchange mechanism distinct from ordinary RFB
ServerCutText. It can carry multiple items and multiple representations of each
item, including text, URLs, rich text and images.

The client enables automatic pasteboard notifications with:

```text
15 00 00 01 00 00 00 00
```

The Mac signals a pasteboard change through MiscStatus command 2. The client
requests its contents with:

```text
0b 00 00 00 00 00 00 00
```

Clipboard data travels as message `0x1F` in either direction. In the observed
Apple Screen Sharing exchange with the all-zero request above, the reply has
no echoed request identifier. Whether the other request bytes can be used to
obtain a correlated reply remains unresolved.

Vicinia serializes its clipboard writes, suppresses an abandoned fetch before
handing its request to the session writer, and checks local and remote
freshness before applying an answer. Once a request has been dispatched, its
late reply can be indistinguishable from the reply to a newer request. These
client checks do not add correlation or cancellation to the wire protocol.
The monitor request enables host notifications. Vicinia's opt-in to automatic
synchronization is a separate client policy governing when to fetch or send:
with it on, Vicinia fetches on a host notification, and sends the local
pasteboard only as part of a paste on the remote desktop, ahead of the paste
keystroke, or on an explicit send. The messages on the wire are the same.

Enabling monitoring does not establish initial delivery. With sharing on,
the Mac’s existing text replaced the iPad’s earlier copy on a 27.2.1 pair.
On the macOS and iPadOS 27.3 pair, that initial transfer was not observed.
The first remote paste instead sent text copied on the iPad before connecting.
New Mac copies during the session still reached the iPad. These observations
do not establish whether an initial notification was sent or which endpoint
accounts for the difference.

```mermaid
sequenceDiagram
    participant C as Client
    participant M as Mac
    C->>M: 0x15 Enable pasteboard notifications
    Note over M: Pasteboard changes
    M->>C: 0x14 MiscStatus, command 2
    C->>M: 0x0B Request pasteboard
    M->>C: 0x1F Compressed pasteboard archive
    Note over C: Local copy / explicit send
    C->>M: 0x1F Compressed pasteboard archive
```

The data message starts with a 16-byte header:

| Offset | Format | Meaning |
| --- | --- | --- |
| 0 | `u8` | `0x1F` |
| 1 | `u8` | Zero in the emitted message |
| 2 | `u8` | Bit 0: promise flag |
| 3 | `u8` | Zero in the emitted message |
| 4 | `u32` | Zero in the emitted message |
| 8 | `u32` | Uncompressed archive length |
| 12 | `u32` | Compressed archive length |
| 16 | bytes | Compressed archive |

The compression format is zlib. A native message can end at a `Z_SYNC_FLUSH`
marker (`00 00 ff ff`) without a final deflate block or Adler-32 trailer. A
receiver must accept this form and check that inflation produces exactly the
declared uncompressed size. Vicinia also accepts complete zlib streams.

The archive is a sequence of items, with no outer item count. Items are read
until the declared uncompressed archive ends:

```text
item:
    u32 flavor_count
    flavor[flavor_count]

flavor:
    u32 type_length | bytes[type_length] UTF-8 type identifier
    u32 reserved
    u32 tag_count
    tag[tag_count]
    u32 data_length | bytes[data_length] data

tag:
    u32 name_length | bytes[name_length] name
    u32 value_length | bytes[value_length] value
```

Type identifiers are Apple's pasteboard type identifiers (for example,
`public.utf8-plain-text`, `public.utf16-plain-text`, `public.url` and
`public.png`). UTF-16 plain text on the wire is big-endian; Vicinia swaps the
byte pairs when translating to and from its local representation.

Vicinia sends full data, with the promise flag, reserved field and tag count
set to zero. It understands the framing of tags and promises but does not
implement promised-file retrieval. Its supported content includes UTF-8 text,
UTF-16 text fallback, URLs, RTF, HTML, PNG, JPEG, TIFF, HEIC and GIF. This is a
client content policy, not a complete list of types supported by HPSS.

Clipboard messages can cross record boundaries. The parser treats a compressed
length above 100 MiB as invalid for the observed native framing. Vicinia applies
stricter engineering bounds (4 MiB buffered compressed input and 16 MiB inflated
archive, among other item and representation limits). A message over the client
buffer limit but within the native framing limit is discarded without buffering
its entire payload. These bounds are not advertised protocol capabilities.

## File copy

Regular files travel over the encrypted control channel as message `0x22`, in
both directions. Vicinia requires the [ServerInit capability](#client-initialization)
for `0x22` and a clear observe-only flag. Every message has a 14-byte
header:

| Offset | Format | Meaning |
| --- | --- | --- |
| 0 | `u8` | `0x22` |
| 1 | `u8` | Zero |
| 2 | `u32` | Length of the rest of the message (8 plus the body) |
| 6 | `u16` | Version, 1 |
| 8 | `u16` | Command |
| 10 | `u32` | Transfer number, chosen by the client: nonzero and distinct among its open transfers |
| 14 | bytes | Body |

| Command | Sender | Body |
| --- | --- | --- |
| 1 | Client | Start send: `u32 flags (1), u32 0, u16 length, path, u8 0`; the Mac sends the item at an absolute path |
| 2 | Client | Start receive: same layout, flags 0; the Mac receives one item into the folder path |
| 5 | Client | Stop: no body; the Mac answers nothing |
| 100 | Sender | Item totals: `u32 flags (bit 0: one file), u32 0, u64 bytes, u64 allocated bytes, u64 files, u64 0, u64 folders, u32 0` |
| 101 | Sender | Item record: 104 fixed bytes, then the name and a NUL |
| 102 | Sender | Data: `u32 length, bytes` |
| 103 | Sender | Compressed data: `u16 method (1, zlib), u32 inflated length, u32 length, bytes` |
| 104 | Sender | End: `u32` status, little-endian, exactly four bytes; 0 is complete, otherwise an OSStatus |
| 200 | Receiver | Result: `i16 status, u16 length, name`; status 0 with the name the item was saved under |

The item record holds `u8 kind (1 file, 2 folder, 3 link)`, `u8` access,
32 bytes of Finder information, `u64` resource-fork and data-fork sizes at
offsets 34 and 42, five dates at offset 50 (created, modified, attributes
modified, accessed, backed up; each `u16` high and `u32` low seconds since
1904 and a `u16` fraction), then `u16` node flags, `u16` level (0 for the top
item), `u16` POSIX mode, `u32` text encoding, `u16` name length and `u16` link
length. Names travel in their HFS form: `:` and `/` are exchanged with the
POSIX name. A sender's data carries the data fork, then the resource fork.
Compressed data messages of one transfer share one zlib stream, each ending at
a sync flush.

```mermaid
sequenceDiagram
    participant C as Client
    participant M as Mac
    C->>M: 0x22 start receive (folder)
    C->>M: 0x22 item totals, item record
    C->>M: 0x22 data … end (0)
    M->>C: 0x22 result (status, saved name)
    M->>C: 0x20 Finder drag report (on the observed selection path)
    Note over C: A distinct user action starts the download
    C->>M: 0x22 start send (absolute path)
    M->>C: 0x22 item totals, item record
    M->>C: 0x22 data or compressed data … end (status)
```

The Mac's messages are accepted with a length field from 8 to 4 MiB; outside
that range the message is a protocol violation. Records of a stopped or
unknown transfer can still arrive and are ignored. Vicinia sends one file per
transfer to the Mac's Desktop (`~/Desktop`), each data message filling at most
one encrypted record (65,480 data bytes), and counts an upload as saved only
on the Mac's result with status 0 to an end it has sent; a result that arrives
while its end is still being sent is held until that send completes, and counts
only if that send sealed the end. A result held for a send that was never sealed
is discarded, never carried to a retry: after a full send queue the transfer ends
as a protocol failure with a stop. It receives
one regular file per transfer, keeps the data fork only, bounds each compressed
message to the bytes still announced (and 16 MiB), refuses folders, packages, links and
multiple items with a stop, and keeps a file only when every announced byte of
both forks arrived and the stored data fork has exactly the announced length.
Vicinia streams one active file at a time with a bounded queue. It stages
incoming data privately and publishes complete downloads in `Documents/Download`,
with an explicit choice on a local name conflict.
Messages of the other direction or of an unknown command are ignored and do not
count as activity of the transfer. A transfer the Mac has not finished when it
is stopped or the connection ends has an unknown result on the Mac.

The Mac reports a drag in progress with message `0x20`: a 16-byte header (type,
three zero bytes, `u32` drag number, `u32` uncompressed and `u32` compressed
lengths) and a compressed archive in the Clipboard format. Its
`public.file-url` flavors name the dragged items; a trailing `/` marks a
folder. Vicinia ignores drag 0 and interprets an empty report as the end of
the drag. Third-party research describes reuse of the drag number and empty
end reports, as detailed in [Acknowledgements](#acknowledgements). Vicinia
uses the end to delimit consecutive drags. It offers the dragged files for
an explicit copy. A drag copied or dismissed while still active stays hidden
until its end or session revocation.
Message `0x1E` answers a drag that the client started on the Mac with the folder
it was dropped in; Vicinia starts no drags and delimits it only. A `0x20`
archive longer than 100 MiB or a `0x1E` path longer than 64 KiB is a protocol
violation; within those bounds an archive above the clipboard's inbound limit
and a path above 1,023 bytes are skipped.

The layouts above are covered by synthetic tests. Native uploads to the
Desktop, downloads following Finder drags and consecutive downloads in one
session were exercised on an iPad with a Mac. This confirms the user-visible
workflow. There is no direct wire observation here of drag-number reuse or
end reports. A Mac-side upload name collision was checked functionally. Its
exact naming rule, original-file byte preservation and behavior on other
hosts remain unspecified, along with the general destination-path and
permission rules and the host's treatment of stopped transfers.

## What is not covered

This document describes one interoperable Adaptive-mode configuration. It does
not define every mode or message understood by Apple's Screen Sharing service.
In particular, it does not establish:

- The complete ViewerInfo capability bitmap, codec-bank parameter grammar,
  media protobuf schema or error-code registry.
- The payload grammar of encodings 1100 and 1101, or the full semantics of
  the metadata encodings that Vicinia only delimits.
- Second-video, multiple-display, HDR or other HPSS modes.
- Folder or link transfers, pause and continue, client-started drags,
  the complete drag pasteboard, or fulfillment of pasteboard promises.
- Input methods that compose text before entering it, dictation, the emoji
  and non-Latin system keyboards, or all login-window transitions.
- The Fn or Globe key, or the host's interpretation of keysyms on macOS
  releases other than those named with each finding.
- The host's internal click-count reconstruction and the complete meaning of
  the pointer and precision-scroll fields whose semantics remain unknown.
- The complete HEVC trailer syntax, end-of-update support in other profiles,
  host stripe scheduling and the causes of remaining lock-screen artifacts.
- Stripe counts other than four and one, and one picture per update beyond
  the single configuration observed.
- How the host uses receiver-report blocks and the rate-report fields, and
  how its rate control behaves on a congested or capacity-limited path.
- Host encoder internals, all reference-picture modes or later control-channel
  key rotation behavior on a real host.
- Compatibility with every macOS release or the security properties of all
  possible HPSS profiles.

## References and verification

The description is based on the protocol and media implementation in Vicinia,
its regression tests and the underlying host observations. The Vicinia 2.0
source includes HEVC LTRP and desktop update finalization, AAC-ELD audio,
clipboard exchange and file copy in both directions. Vicinia 2.1 adds the
keyboard modifier behavior described above. Later source adds the
receiver-report statistics, the stripe-count check and the rate-report
feedback rules. Vicinia 2.2.2 adds the character keysyms, the key repeat and
the padded SRP proof described above. The source and
test coverage establish what the client implements. Physical interoperability
and observed wire behavior retain the scope stated in each section.

The relevant source files are under `Vicinia/Session/`, `Vicinia/Media/`,
`Vicinia/Render/` and `Vicinia/Input/`. The tests under `ViciniaTests/` include fixed wire vectors,
synthetic messages, encrypted records, media fixtures and simulated host
exchanges. Useful starting points are:

| Area | Implementation | Tests |
| --- | --- | --- |
| Authentication | `HPSSAuthenticator.swift`, `SRPClient.swift`, `HostIdentity.swift` | `AuthenticationTests.swift`, `OracleVectors.swift` |
| Control and record framing | `HPSSSession.swift`, `RecordLayer.swift`, `RFBMessages.swift` | `TransportSecurityTests.swift`, `SessionControlTests.swift` |
| Display and input | `RFBMessages.swift`, `DisplayGeometry.swift`, `InputState.swift`, `Cursor.swift` | `DisplayTests.swift`, `InputTests.swift`, `MediaPathTests.swift` |
| Click counts | `InputState.swift`, `DesktopView.swift`, `SessionController.swift` | `InputTests.swift`, `SessionControlTests.swift` |
| Keyboard modifiers | `KeyboardAccessory.swift`, `DesktopView.swift`, `InputState.swift` | `KeyboardAccessoryTests.swift`, `SessionControlTests.swift`, `GestureOwnershipTests.swift` |
| Precision scrolling | `HPSSSession.swift`, `PrecisionScroll.swift`, `InputState.swift`, `DisplayGeometry.swift` | `PrecisionScrollTests.swift`, `ScrollMomentumTests.swift`, `SessionControlTests.swift` |
| Media negotiation and HEVC | `MediaOffer.swift`, `HEVCAssembler.swift`, `MediaTransport.swift`, `MediaPipeline.swift` | `MediaPathTests.swift`, `RecoveryTests.swift`, `StripeCountNegotiationTests.swift`, `HEVC444Fixture.swift` |
| HEVC update finality | `HEVCAssembler.swift`, `MediaPipeline.swift`, `DesktopUpdates.swift` | `UpdateFinalityTests.swift` |
| LTRP, receiver reports and rate control | `ReferenceAcknowledgment.swift`, `MediaFeedback.swift`, `MediaTransport.swift` | `ReferenceAcknowledgmentTests.swift`, `ReceiverReportTests.swift`, `TransportSecurityTests.swift` |
| Audio | `AudioStream.swift`, `AudioPipeline.swift`, `AVClockCorrelator.swift` | `AudioTests.swift`, `AVClockCorrelatorTests.swift` |
| Clipboard | `ClipboardWire.swift`, `ClipboardFormats.swift`, `ClipboardBridge.swift` | `ClipboardWireTests.swift`, `ClipboardFormatsTests.swift`, `ClipboardSessionTests.swift` |
| File copy and drag | `FileCopyWire.swift`, `FileTransfers.swift`, `FileTransferStorage.swift` | `FileTransferTests.swift`, `ClipboardSessionTests.swift` |

Related public standards:

- [RFC 6143](https://www.rfc-editor.org/rfc/rfc6143) — Remote Framebuffer Protocol.
- [RFC 5054](https://www.rfc-editor.org/rfc/rfc5054) — SRP groups and parameters.
- [RFC 3550](https://www.rfc-editor.org/rfc/rfc3550) — RTP and RTCP.
- [RFC 3711](https://www.rfc-editor.org/rfc/rfc3711) and [RFC 6188](https://www.rfc-editor.org/rfc/rfc6188) — SRTP and AES-256 counter-mode suites.
- [RFC 5761](https://www.rfc-editor.org/rfc/rfc5761) — RTP/RTCP multiplexing.
- [RFC 7798](https://www.rfc-editor.org/rfc/rfc7798) — HEVC RTP payload format.
- [RFC 3640](https://www.rfc-editor.org/rfc/rfc3640) — MPEG-4 RTP payload format (the HPSS audio profile described above does not use its AU headers).
- [ITU-T H.265](https://www.itu.int/rec/T-REC-H.265) — HEVC bitstream syntax.

The standards describe the underlying building blocks. Apple's extensions and
its deviations from those standards are described separately above.

## Acknowledgements

Vicinia's understanding of HPSS draws on its own protocol analysis,
interoperability testing and publicly available reverse-engineering research.

- Open Screen Sharing informed the click-count flags, precision-scroll
  capability and layouts, clipboard zlib flush behavior, and file copy, drag
  and drop-destination layouts. Its upstream implementation is licensed
  GPL-3.0-or-later. [Repository](https://github.com/nekohasekai/open-screen-sharing)
  · [v1.0.11 revision](https://github.com/nekohasekai/open-screen-sharing/tree/d759656204e5370eca75dccce858ed8cab311683)
  · [Drag report notes at `fb92466`](https://github.com/nekohasekai/open-screen-sharing/blob/fb92466a36aee9c6efd85a0838b6f8290860c949/internal/rfb/drag.go#L109-L144)
- iShareScreen informed the AAC-ELD wire analysis and clipboard zlib flush
  handling. The iShareScreen oracle also informed reference test vectors.
  [Protocol notes, including §§10.3–10.5](https://github.com/renegadelink/iShareScreen/blob/9ab40d3a3151524f954cff9d6239d891197c1705/docs/apple_vnc_rfc.md)
  · [AAC-ELD source](https://github.com/renegadelink/iShareScreen/blob/9ab40d3a3151524f954cff9d6239d891197c1705/src/isharescreen/proxy/media/aac_eld.py)
  · [Oracle revision](https://github.com/madmalkav/iShareScreen/tree/143e755329c62ee81c9ddcf2d01394bc0a113d77)
- The remotex rate-control notes informed the RCTL layout.
- [Marionette](https://github.com/TuringSoftware/Marionette),
  [OpenScreens](https://github.com/burakgon/OpenScreens) and Open Screen
  Sharing informed the choice of the rate-report feedback rules (the
  loss-burst bits and the first-packet latching of echo, hold and count) and
  the one-picture-per-update experiment. The implementation is Vicinia's own,
  and the host observations reported for these areas are from Vicinia's own
  sessions.

Third-party source code remains subject to its respective license.
[Third-party notices](../THIRD_PARTY_NOTICES.md)
