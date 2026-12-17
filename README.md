# RpmsgReader

A Swift reader for rights-protected Outlook messages: the message.rpmsg attachment that Outlook, Exchange and Microsoft Purview send in place of a message protected with Information Rights Management ([MS-OXORMMS](https://learn.microsoft.com/en-us/openspecs/exchange_server_protocols/ms-oxormms/)).

The message itself is encrypted, and only the organization's licensing server gives out the key. The file's publishing licence isn't encrypted, so the reader can say who protected the message, when, with which rights template, and which server to ask for access.

It depends on [CompoundFileReader](https://github.com/hughbe/CompoundFileReader) and [Inflate](https://github.com/hughbe/Inflate), and builds on Apple platforms and Linux.

## Installation

```swift
.package(url: "https://github.com/hughbe/RpmsgReader", from: "1.0.0")
```

## Usage

```swift
import RpmsgReader

let file = try RpmsgFile(data: attachmentData)   // or RpmsgFile(contentsOf:)
let license = file.license
license?.owner                                   // "alice@example.com"
license?.issuedTime                              // When it was protected
license?.templateDescription()?.name             // "Confidential"
license?.templateDescription()?.description      // "Recipients can read this message but can't forward it."
license?.licensingURL                            // https://rms.example.com/_wmcs/licensing
license?.referral?.email                         // The person to ask for access
file.contentLength                               // The size of the message before it was encrypted
file.issues                                      // What the reader worked around
```

An Outlook message also keeps a copy of the licence in its `PidNameRightsManagementLicense` property, so a program can show who protected it without opening the attachment. Pass the property's first value to `RightsLicense(rightsManagementLicense:)`.

`RightsLicense.certificates` has every `XrML` element in the licence as `XrMLElement` values, for the parts that have no property of their own.

## The file format

An .rpmsg file starts with 8 bytes (`76 E8 04 60 C4 11 E3 86`), followed by blocks of 4096 bytes or less, each with a 12-byte header. In the files Microsoft 365 writes, the blocks hold one zlib stream, flushed at the end of each block and never finished, so it has no final block and no checksum. The reader also reads files with each block compressed on its own. Decompressed, the blocks make a compound file. Its `\x06DataSpaces` storage holds the licence, and its `\x09DRMContent` stream holds the length of the message and the message encrypted with AES. `RpmsgFile.decompress(_:)` gives the compound file, and `encryptedContent()` gives the encrypted bytes.

### Damaged data

A damaged block after the first ends the data there, and the reader goes on with what it has, which is enough if the compound file's directory came before the damage. A licence whose header can't be read is found by looking for its XML. Each of these is recorded in `issues`. The reader throws if the data doesn't start with the prefix, the first block can't be decompressed, or the result isn't a compound file.

## Speed

Decompression uses [Inflate](https://github.com/hughbe/Inflate). On an Apple M4, 27 MB of blocks decompress to 32 MB in about 85 milliseconds. To measure it on your own machine, run:

```sh
RPMSG_BENCHMARK=1 swift test -c release --filter BenchmarkTests
```

## What it doesn't do

- It doesn't decrypt the message. That needs a use licence from the organization's licensing server, which only people the licence allows can get.
- It doesn't read the rights in the licence, which are encrypted for the licensing server.
- It doesn't check the licence's signatures.

## Test data

`Scripts/make-test-data.py` builds the test files as [MS-OXORMMS] and [MS-RMPR] describe them, with a licence for a made-up organization and random bytes for the encrypted content. The block layout and the licence's shape were checked against a message encrypted by Microsoft 365, which isn't included because it has no licence for reuse.
