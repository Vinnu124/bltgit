# bltgit

[![CI](https://github.com/Vinnu124/bltgit/actions/workflows/build.yml/badge.svg)](https://github.com/Vinnu124/bltgit/actions/workflows/build.yml)
[![Release](https://github.com/Vinnu124/bltgit/actions/workflows/release.yml/badge.svg)](https://github.com/Vinnu124/bltgit/actions/workflows/release.yml)
[![Swift 6](https://img.shields.io/badge/Swift-6.0-orange.svg)](https://swift.org)
[![Platform](https://img.shields.io/badge/platform-macOS%2013%2B-lightgrey.svg)](https://www.apple.com/macos/)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

> **Peer-to-peer Git over Bluetooth.** Push, pull and clone repositories between nearby Macs with no Wi-Fi, no internet and no server.

Two laptops on a plane. A hotel with captive-portal Wi-Fi. A workshop with no network at all. `bltgit` moves real Git packfiles directly between two Macs over a Bluetooth L2CAP channel, so you can keep working the way you already do.

```bash
# On the Mac with the commits
bltgit serve

# On the other Mac
bltgit clone "Other-MacBook" ./project
bltgit pull  "Other-MacBook"
bltgit push  "Other-MacBook"
```

---

## Contents

- [How it works](#how-it-works)
- [Install](#install)
- [Usage](#usage)
- [Safety rules](#safety-rules)
- [Testing](#testing)
- [Security](#security)
- [Limitations](#limitations)
- [Contributing](#contributing)
- [License](#license)

---

## How it works

A session has four phases. The client always drives; the server answers.

```mermaid
sequenceDiagram
    autonumber
    participant C as Client<br/>(bltgit pull)
    participant S as Server<br/>(bltgit serve)

    rect rgb(240, 246, 252)
    note over C,S: Phase 1. Discovery
    S->>S: publish L2CAP PSM in a GATT characteristic
    S-->>C: BLE advertisement (service UUID + host name)
    C->>S: read the PSM, open an L2CAP channel
    end

    rect rgb(245, 240, 252)
    note over C,S: Phase 2. Pairing (first connection only)
    C->>S: "have we paired?" (a claim, not a credential)
    S->>C: "have we paired?"
    S->>S: display a 6-digit PIN
    S->>C: random 16-byte nonce
    C->>C: operator types the PIN from the other screen
    C->>S: HMAC-SHA256 of PIN over nonce plus context
    S->>S: recompute, compare in constant time, ask the operator
    S->>C: verdict + a fresh 32-byte shared secret
    note over C,S: later connections use a mutual challenge-response<br/>over the stored secret, with no PIN
    end

    rect rgb(240, 252, 244)
    note over C,S: Phase 3. Negotiation (pkt-line framed)
    S->>C: ref advertisement, with symref=HEAD:refs/heads/main
    C->>S: bltgit-request fetch 2
    C->>S: want OID, then flush
    C->>S: have OID, then done
    S->>C: NAK
    end

    rect rgb(252, 248, 240)
    note over C,S: Phase 4. Transfer (chunked, resumable)
    S->>S: git pack-objects --revs --stdout
    S->>C: session header (id, chunks, bytes)
    C->>S: resume-from sequence number
    loop per 60 KB chunk
        S->>C: seq + length + payload
        C->>S: ACK seq
        C->>C: checkpoint to ~/.config/bltgit/resume
    end
    C->>C: git index-pack --fix-thin --stdin
    C->>C: fast-forward the ref, then check out
    end
```

If the link drops mid-transfer, run the same command again: the receiver replies with the chunk it got to and the sender picks up from there.

---

## Install

### From a release

```bash
unzip bltgit-v1.0.0-macos-universal.zip
sudo mv bltgit /usr/local/bin/bltgit
xattr -d com.apple.quarantine /usr/local/bin/bltgit   # unsigned build
```

### From source

```bash
git clone https://github.com/Vinnu124/bltgit.git
cd bltgit
swift build -c release
sudo cp "$(swift build -c release --show-bin-path)/bltgit" /usr/local/bin/bltgit
```

### Requirements

| | |
|---|---|
| macOS | 13 or later |
| Swift | 6.0 toolchain to build |
| Hardware | Bluetooth (built into every Mac) |
| Also needed | `git` on both machines |

On first run macOS asks for Bluetooth permission. If you miss the prompt, grant it under **System Settings → Privacy & Security → Bluetooth**.

---

## Usage

### Serve a repository

```bash
bltgit serve                    # the current directory
bltgit serve ~/code/my-project  # somewhere else
```

```
Serving /Users/you/code/my-project as "Rohans-MacBook-Pro"
Waiting for connections. Press Ctrl-C to stop.
```

The Mac advertises itself under its host name and handles one session at a time. It serves pull, push, log and status requests.

### Find the other Mac

```bash
bltgit discover
```

```
  Rohans-MacBook-Pro  4C9E2A10-8B3F-4D21-9A77-1E5C3B8D6F04  RSSI -52 dBm
```

Scanning runs for 10 seconds. In a busy radio environment, scan longer:

```bash
bltgit discover --timeout 30
```

Every command that takes a device accepts either the name (case-insensitive) or that UUID.

### Clone, fetch, pull, push

```bash
bltgit clone "Rohans-MacBook-Pro" ./project   # into an empty directory
bltgit fetch "Rohans-MacBook-Pro"             # into refs/remotes/bltgit/, tree untouched
bltgit pull  "Rohans-MacBook-Pro"             # fetch, then fast-forward the branch
bltgit push  "Rohans-MacBook-Pro"             # send the current branch
```

### Look before you sync

```bash
bltgit ping   "Rohans-MacBook-Pro"   # reachable and paired?
bltgit log    "Rohans-MacBook-Pro"   # their recent commits, nothing downloaded
bltgit status "Rohans-MacBook-Pro"   # branch comparison, no data transferred
bltgit diff   "Rohans-MacBook-Pro"   # what a pull would bring in
```

```
$ bltgit status "Rohans-MacBook-Pro"
Status vs Rohans-MacBook-Pro:
------------------------------------------------------------
  develop  2 commits ahead
  feature  diverged (1 ahead, 3 behind)
  main     up to date
  old-exp  local only
```

### Manage pairings

```bash
bltgit devices                      # list paired devices
bltgit unpair "Rohans-MacBook-Pro"  # forget one; the next connect re-pairs
```

### Exit codes

Every failure has its own code, so scripts can branch on it.

| Code | Meaning |
|---:|---|
| 0 | Success |
| 1 | Unspecified failure |
| 2 | Bad command line |
| 3 | Bluetooth off, unauthorized or missing |
| 4 | No such device |
| 5 | Connection failed or dropped |
| 6 | Pairing refused or authentication failed |
| 7 | The peer is not speaking this protocol |
| 8 | A git operation failed |
| 9 | Refused, to avoid losing work |

---

## Safety rules

`bltgit` would rather stop than lose a commit.

- **`pull` is fast-forward only.** If your branch and the peer's have both moved, nothing local changes. The fetched commits wait in `refs/remotes/bltgit/<branch>` for you to `git merge` or `git rebase`.
- **`pull` will not run over uncommitted changes.** Commit or stash first, or pass `--force` if you really do want the working tree reset.
- **`push` cannot rewrite the peer's history.** The peer refuses any update that is not a fast-forward, and any update whose expected old value no longer matches. There is no force-push.
- **`clone` will not write into a directory that already has something in it.**
- **`fetch` never touches your branches or your working tree.**

---

## Testing

The hard part of testing this project is that it looks like it needs two Macs. It does not.

The transport is behind a `DataStream` protocol. On hardware that is a CoreBluetooth L2CAP channel; in the suite it is `InMemoryStream`, a loopback pair wired back to back inside one process. Everything above the radio is the same code either way: pkt-line framing, request parsing, want/have negotiation, chunked transfer, packfile generation and import, ref updates, and pairing.

```mermaid
graph TD
    subgraph same["Identical in tests and on hardware"]
        CLI[CLI commands] --> GC[GitClient / GitServer]
        GC --> PKT[PktLine framing]
        GC --> CT[ChunkedTransfer]
        CT --> RS[ResumeStore]
        GC --> RM[RepoManager]
        RM --> GIT[(real git<br/>subprocesses)]
        GC --> PM[PairingManager]
        PM --> TS[(TrustStore)]
    end

    PKT --> DS{{DataStream}}
    CT --> DS
    PM --> DS

    DS -->|production| BR[StreamBridge<br/>CoreBluetooth L2CAP]
    DS -->|tests| IM[InMemoryStream<br/>in-process loopback]

    BR -.-> HW([Bluetooth radio])
    IM -.-> SIM([no hardware needed])

    classDef swapped fill:#fff4e6,stroke:#d9822b,stroke-width:2px
    classDef hw fill:#f0f0f0,stroke:#999,stroke-dasharray:4 3
    class DS,BR,IM swapped
    class HW,SIM hw
```

So a test can stand up two real Git repositories in temp directories, run a real `GitServer` against a real `GitClient` between them, and assert on what actually landed on disk:

```swift
let outcome = try await PeerSession.run(
    serverRepo: server.manager, clientRepo: clientManager
) { client in
    let (_, outcome) = try await client.pull()
    return outcome
}

#expect(outcome == .fastForwarded(branch: "main", to: serverHead, commits: 2))
#expect(client.fileContents("later.txt") == "late\n")
```

`InMemoryStream` can also sever itself after a set number of bytes, which is how the resume path is tested: the suite drops the link mid-transfer, checks the checkpoint landed on a chunk boundary, reconnects, and asserts the reassembled pack is byte-for-byte correct.

```bash
swift test                              # all of it
swift test --filter SyncSimulation      # just the two-peer syncs
swift test --filter Security            # validation, pairing, trust store
```

150 tests cover full clone / fetch / pull / push round trips, diverged branches, dirty working trees, empty repositories, tags, multi-branch clones, packs spanning many chunks, interrupted transfers, malformed peer input, and the pairing handshake end to end.

---

## Security

The threat model is "someone else in Bluetooth range".

- **The PIN never leaves the Mac that displays it.** The server sends a random nonce; the client replies with `HMAC-SHA256(PIN, nonce ‖ context)`. The proof is bound to a fresh nonce, so it cannot be replayed or precomputed, and nothing on the wire can be inverted to recover the PIN.
- **Reconnects are authenticated.** Both sides prove they hold the 32-byte secret agreed at pairing time, via a mutual challenge-response with per-direction contexts. Presenting a paired device's Bluetooth identifier is not enough.
- **The L2CAP channel is published with `withEncryption: true`,** so the pairing secret is exchanged over a link-layer-encrypted channel.
- **Every name a peer sends is validated before it reaches `git`.** Object IDs must be 40 or 64 lowercase hex digits; ref names must be fully qualified under `refs/` and pass Git's own naming rules. A peer cannot advertise a ref called `--upload-pack=…` and have it parsed as an option.
- **Peer-supplied text is clamped and stripped before it is printed,** so a hostile ref name cannot flood the terminal or smuggle escape sequences into it.
- **The trust store is written atomically with mode 0600.** It holds pairing secrets.
- **Declared sizes are bounded.** A peer cannot make the receiver allocate a 4 GB chunk, buffer without limit, or claim more bytes than it sends.

Found something? Open an issue. For anything you would rather not post publicly, mark it as a security report.

---

## Limitations

- **macOS only.** iOS cannot act as an L2CAP server through CoreBluetooth.
- **One session at a time.** A second peer is declined while a sync is in progress, rather than letting two `git` processes race on the same repository.
- **Throughput is Bluetooth throughput.** Fine for source trees; slow for repositories with large binary history.
- **`push` sends the current branch only.** There is no `--all`, and no ref deletion over the wire.
- **Trust is keyed on the CoreBluetooth peripheral identifier.** That identifier is stable per host pair and the pairing secret is what actually authenticates, but bltgit does not bind a long-term device key beyond it.
- **Release binaries are unsigned,** so macOS quarantines them until you clear the attribute.

---

## Contributing

```bash
swift build            # compile
swift test             # run the suite
swift build -c release # optimised build
```

CI builds on macOS, runs the full suite in parallel, builds release, checks the binary runs, and fails on any warning. Please keep it green, and add a test alongside a behaviour change. The simulation harness makes most protocol behaviour reachable without hardware.

---

## License

MIT. See [LICENSE](LICENSE).
