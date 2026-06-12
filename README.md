# Caldera / Snapjack multi-room protocol notes

These are working notes from reverse-engineering the multi-room audio protocol used by
**Caldera Music** (the protocol is called **Snapjack** internally, and the audio transport is
called **xita**). The goal is to let a third-party player, specifically
[Music Assistant](https://github.com/music-assistant), join a Caldera multi-room group as a
first-class member.

The repo holds three things:

- `capture.sh`, a packet-capture harness that records a live Caldera session.
- `docs/samples/`, real captured payloads (discovery beacon, WebSocket messages, the EventSource
  stream, and xita packet framing).
- this README, which writes up everything we currently understand.

**Where we are:** the control side is fully decoded. The xita audio framing is decoded
structurally (magic, packet types, field layout), and the remaining gaps are listed under
[Open questions](#open-questions).

**A note on how this was obtained.** Caldera and its protocol are closed. There is no published
spec, SDK, or any stated plan to open-source it (see [References](#references)). Everything here
came from passively watching traffic between machines on a home LAN that the author owns, plus
reading strings and symbols out of the shipped binary. None of it involves touching anyone else's
network or breaking encryption. Because the format is private, it can change between Caldera
releases without warning, so treat all of this as pinned to the version listed below.

## Contents

- [What Caldera is](#what-caldera-is)
- [The binary and runtime](#the-binary-and-runtime)
- [Ports](#ports)
- [How it fits together](#how-it-fits-together)
- [Discovery](#discovery)
- [Mesh control over WebSocket](#mesh-control-over-websocket)
- [Plex Companion: control and state](#plex-companion-control-and-state)
- [The xita audio transport](#the-xita-audio-transport)
- [Open questions](#open-questions)
- [Reproducing the captures](#reproducing-the-captures)
- [References](#references)
- [Notes for implementers](#notes-for-implementers)

## What Caldera is

Caldera Music is a family of Plex-powered music players (an Apple TV app, a desktop "Amp", and a
headless Linux build) from Elan Feingold, who also created Plexamp. Caldera nodes can be grouped
for synchronized multi-room playback, and they are driven remotely from Plexamp running on a
phone, tablet, or desktop, which acts as the controller.

It is not Snapcast, but the audio side behaves a lot like Snapcast: one node (the leader) decodes
a track once and streams PCM to the other members of the group (the sinks), which all render it in
lockstep. The control and grouping layer is custom, and it rides on top of Plex's existing
Companion remote-control protocol rather than replacing it.

There are two cooperating subsystems, named here the way they are named in the binary's symbols:

- **Snapjack** handles discovery, mesh membership, grouping, and per-node state. The relevant
  classes are `SnapjackMesh`, `SnapjackNode`, `SnapjackControl`, `SnapjackDiscovery`,
  `SnapjackMeshStore`, `SnapjackBridge`, plus `WebSocketClient`, `EventSourceClient`, and
  `UvAsyncTcpClient`.
- **xita** is the audio transport (`XitaStream`, `LiveSender`). It is a PCM streamer with a
  receiver-side clock and resampler that lock the sink to the leader.

The HTTP and WebSocket servers are built on uWebSockets, and the event loop is libuv.

## The binary and runtime

Everything below was observed on the headless Linux build.

| Item | Value |
| --- | --- |
| Executable | `~/caldera-music/bin/caldera-music` (ships its own ffmpeg libs in `../lib`) |
| Version | `1.0.44` (from `~/caldera-music/VERSION`) |
| Mesh protocol version | `2.0.0` (the `meshVersion` field in EventSource state) |
| Node protocol version | `1` (discovery beacon `node.version`); app `version` is `1.0.0` |
| Service | systemd user unit `caldera-music.service`, started with `--config %h/.config/caldera-music` |
| Config dir | `~/.config/caldera-music/` |
| Audio out | ALSA, 44100 Hz, 2 channels, 32-bit float |

The config directory is worth knowing well, because lining the log up against a capture is the
fastest way to understand a flow:

- `preferences.json` holds `audio.masterVolume`, `audio.outputDeviceUid`,
  `companion.clientIdentifier`, `companion.clientName`, and a `plex.token`. That token is a Plex
  auth secret, so never commit this file.
- `devices.json` is the cached Plex device list (the Plex Media Server plus every Companion player,
  including other Caldera and Music Assistant nodes), keyed by an `accountHash`. Each entry carries
  `clientIdentifier`, `connections[]`, `name`, `product`, and `provides` (for example
  `client,player,pubsub-player` for a player, or `server` for the PMS).
- `snapjack/State.json` is this node's Snapjack identity and state:
  `{uuid, state:{capabilities, equalizer{bands,enabled,gain}, source, volume}}`.
- `Caldera Music.log` is a detailed, component-tagged log (`PlexCompanion`, `Snapjack`,
  `SnapjackBridge`, `Xita`, `PlaybackController`, `Mixer`, `ALSA`, `DeviceManager`, and more). It is
  the single most useful thing for correlating wire traffic with internal state.

## Ports

This is one running node; other nodes look the same. "Negotiated" means the value is chosen at
runtime rather than fixed.

| Port | Proto | Role |
| --- | --- | --- |
| 32500 | TCP | Plex Companion HTTP control server (playback, grouping, and the EventSource stream) |
| 32412 | UDP | GDM, Plex's discovery for Companion devices |
| 32414 | UDP | GDM HELLO broadcasts |
| 1998 | TCP | Snapjack mesh control, a uWebSockets WebSocket server carrying JSON messages |
| 2000 | TCP | a second Snapjack uWS port whose role we have not fully pinned down |
| 44201 | UDP | Snapjack discovery, multicast 224.0.0.234, one beacon per second |
| 45290 | UDP | Snapjack discovery response and peer-probe socket |
| 9999 | UDP | the xita default audio port, though the port actually used is negotiated (5000 was seen) |
| negotiated | UDP | the xita receive port for a given sink (5000 in our capture); the sender uses an ephemeral port |

One warning worth repeating, because it cost a whole capture run. The xita audio port is
negotiated, and the audio is plain unicast between the two node IPs. If your capture filter is
scoped to "the ports we know about," it will quietly drop the PCM, and you will see grouping happen
and hear audio while capturing zero audio packets. We briefly concluded from that that each node
fetches from Plex independently, which is wrong. Always capture the full peer host, which is what
`capture.sh` does by filtering on `host <peer>` rather than a port list.

## How it fits together

```
                 +-------------+   Plex Companion (control: playMedia, setSinksForSource, ...)
                 |   Plexamp   |------------------------------------------------+
                 | controller  |                                               |
                 +-------------+                                               v
                                                              +---------------------------+
   Plex Media Server  <-- fetch track (leader only) ----------|  Caldera node A (LEADER)  |
   (library, streams)                                         |  source = A               |
        ^                                                     +---------------------------+
        | leader fetches and decodes once                       |          |           |
        |                                                       | Snapjack | xita PCM  | EventSource
        |                                                       | WS :1998 | "znjb"    | state mirror
        |                                                       v          v           v
        |                                                  +---------------------------+
        +----------(sinks do NOT fetch from Plex)----------|  Caldera node B (SINK)    |
                                                           | receives PCM, clock-locks |
                                                           +---------------------------+
```

Four channels are in play. Two are existing Plex technology and two are specific to Snapjack:

- Plex Companion control over HTTP on 32500. Plexamp drives playback here, and grouping commands
  arrive here too (the `setSinksForSource` route).
- The Companion EventSource, also on 32500, a chunked server-sent-events stream where each node
  publishes its own playback state so peers can mirror now-playing.
- Snapjack discovery, a JSON beacon over UDP multicast 224.0.0.234:44201.
- Snapjack mesh control over WebSocket on 1998, carrying membership, node volume and EQ, grouping,
  and per-sink volume.
- The xita audio path, unicast leader to sink on a negotiated UDP port, carrying the actual PCM.

The grouping model is the key idea, and it is simpler than it first looks. A group is expressed as
"for audio source X, the set of sinks is [X, Y, Z]." There is no separate leader election: the
source is the leader. You create or tear down a group purely by editing that sink set, with
`SetSinksForSource`. The source streams xita PCM to every sink in the set, and a source always
lists itself as a sink so that it keeps playing locally too.

## Discovery

Discovery is a single JSON datagram sent to multicast group 224.0.0.234 on UDP port 44201, from an
ephemeral source port, pinned to the node's primary LAN interface, once every `interval`
milliseconds (1000). The full payload is in
[`docs/samples/discovery-beacon.json`](./docs/samples/discovery-beacon.json), and it looks like
this:

```json
{
  "available": true,
  "data": {
    "companionPort": 32500,
    "node": {
      "addresses": [{ "address": "192.168.1.10", "name": "eth0" }],
      "uuid": "11111111-1111-1111-1111-111111111111",
      "version": 1
    },
    "port": 1998,
    "proto": "tcp"
  },
  "interval": 1000,
  "name": "node-a"
}
```

The fields that matter: `name` is the human-readable node name; `data.node.uuid` is the node's
stable Snapjack identity (the same value stored in `snapjack/State.json`); `data.node.addresses[]`
lists reachable address and interface pairs; `data.companionPort` is the node's Plex Companion port
and ties the Snapjack node back to its Plex identity (the `SnapjackBridge` uses this to map Plex
devices onto mesh nodes); `data.port` with `data.proto` tells you where to reach this node's mesh
control (1998/tcp); and `interval` lets listeners age peers out.

There is also a probe path on UDP 45290. The log shows lines like "SnapjackNode: probe at <ip>
found peer <uuid>", which is the node actively resolving a peer it knows about from the Plex device
list but has not yet heard on multicast. This helps on networks where multicast is unreliable.

To be discovered, a client multicasts this beacon advertising its own uuid, companionPort, and mesh
control port.

## Mesh control over WebSocket

Mesh control is a WebSocket on TCP 1998 at path `/`. The upgrade is a plain `GET / HTTP/1.1` with
the standard `Sec-WebSocket-*` handshake, and the server returns a `uWebSockets: 20` header.
Messages are TEXT frames (opcode 0x1), and a single frame can hold several JSON objects one after
another. Both ends of a pair connect, so you see frames flowing in both directions.

Because each link is point-to-point between a pair of nodes, a command that targets one sink does
not need to name it: it is addressed by which connection it is sent on. That is why `SetSinkVolume`
carries only `{volume}`.

Every message except a bare `ping` uses this envelope:

```jsonc
{ "data": <payload>, "method": "<Method>", "sentAt": <epoch-ms float>, "source": "<node-uuid>" }
```

`sentAt` is wall-clock epoch in milliseconds with a sub-millisecond fraction, and it is probably
also used as a coarse time reference. `source` is the sending node's uuid.

The methods we have seen, with real payloads in
[`docs/samples/ws-mesh-messages.jsonl`](./docs/samples/ws-mesh-messages.jsonl):

| Method | `data` shape | Meaning |
| --- | --- | --- |
| `Hello` | `{capabilities, version}` | sent right after the WebSocket connects |
| `SetNodeState` | `{capabilities, equalizer{bands,enabled,gain}, source, version, volume}` | a node reports its own master volume and EQ |
| `SetState` | same shape as `SetNodeState` | broadcast variant of node state |
| `MeshUpdate` | `[{addresses:[{address,name}], name, uuid}, ...]` | the sender's known peer list, resent about every 5 seconds |
| `ping` | the literal `{"data":"ping"}` | keepalive |
| `SetSinksForSource` | `{source:<uuid>, sinks:[<uuid>, ...]}` | the grouping primitive: defines the sink set for a source. Adding a sink groups, removing one ungroups |
| `SetSinkVolume` | `{volume:<0-100>}` | sets the volume of the sink on this connection, streamed while a slider is dragged |

Here is a real group, ungroup, regroup sequence from one capture, with the source and sink roles
flipping at the end:

```
t=+666.7s  SetSinksForSource source=A sinks=[A, B]   group (A + B)
t=+682.9s  SetSinkVolume {volume:96}, {90}, {82}...   B's volume dragged down
t=+763.0s  SetSinksForSource source=A sinks=[A]       ungroup (B removed)
t=+765.4s  SetSinksForSource source=A sinks=[A, B]    regroup
...later...
t=+1333.9s SetSinksForSource source=B sinks=[B, A]    B becomes leader, A becomes sink
```

## Plex Companion: control and state

This layer is ordinary Plex Companion, the same protocol Plexamp uses to drive any Plex player.
Each node serves it over HTTP on 32500 and advertises itself via GDM on UDP 32412. It is the half
that an existing Plex-player implementation, such as Music Assistant's `plex_connect` provider,
already speaks. Two parts of it matter for multi-room.

First, grouping also arrives here as an HTTP route. When you group in Plexamp, the controller sends
the source node:

```
GET /player/playback/setSinksForSource?source=<uuid>&sinks=<csv-of-uuids>
```

The log shows it as "PlexCompanion: HTTP GET /player/playback/setSinksForSource source=A sinks=B".
The source node then propagates it to peers as the WebSocket `SetSinksForSource` message described
above. So a client can accept grouping either as this HTTP route or as the WebSocket message: they
carry the same `{source, sinks}` data. The other Companion playback routes are the standard ones:
`/player/playback/playMedia`, `/play`, `/pause`, `/stop`, `/skipNext`, `/skipPrevious`, `/seekTo`,
`/stepForward`, `/stepBack`, `/setParameters`, `/refreshPlayQueue`, `/createPlayQueue`, plus
`/player/timeline/{subscribe,unsubscribe,poll}` and `/resources`.

Second, each node exposes a server-sent-events stream:

```
GET /:/eventsource/notifications     ->  Content-Type: text/event-stream (chunked)
```

It pushes an `event: state` message whenever playback changes, plus periodic `event: ping`. The
state payload carries the node's current Plex item and position. The full sample is in
[`docs/samples/eventsource-state.txt`](./docs/samples/eventsource-state.txt), and the important
fields look like this:

```
event: state
data: {"key":"/library/metadata/100000","playQueueID":"90000","title":"Example Track",
       "state":"playing","time":268570,"duration":428307,"meshVersion":"2.0.0",
       "playerName":"node-b","volume":72,"type":"track", ...}
```

`state` is one of stopped, buffering, playing, or paused. `time` and `duration` are in
milliseconds, and `key` is a Plex `/library/metadata/<id>` path. Nodes subscribe to each other's
stream (this is the `EventSourceClient` in the binary). This is the now-playing mirror, not the
audio path; the audio is xita PCM. Note that the track metadata is also embedded directly in the
xita type-2 packets, so a pure-audio sink can show now-playing without subscribing to the
EventSource at all.

## The xita audio transport

This is the synchronized audio path, and the full byte-level breakdown is in
[`docs/samples/xita-headers.hex`](./docs/samples/xita-headers.hex).

It is UDP, unicast from leader to sink. The receiver binds a negotiated port (5000 in our capture,
9999 by default), and the sender uses an ephemeral port. The leader's `LiveSender` adds one
destination per sink, which the log records as "Xita: LiveSender: added destination
192.168.1.20:5000". The audio is 44100 Hz, 2 channels, 32-bit float, interleaved left and right. A
1024-frame period is split into 6 packets of up to 181 frames each, and steady-state datagram
payloads are around 1388 or 1396 bytes.

Every packet starts with the 4-byte magic `0x7a6e6a62`, which is ASCII "znjb", and byte 4 selects
the packet type. All multi-byte integers are big-endian. There are three packet types.

Type 0 is the stream config, a 40-byte payload that carries the sample rate (`0x0000ac44` = 44100),
the period size (`0x0400` = 1024 frames), the channel and format bytes (`02 02`), the starting
frame index, and an 8-byte clock anchor that the receiver's PLL uses.

Type 1 is audio data. After the magic and type byte there is a flags byte (`0x01` marks the first
packet of a period, otherwise `0x00`), the channel/format bytes, a cumulative frame index that
increments by the per-packet frame count and so acts as an absolute sample clock, a frames-in-this-
packet count, and a monotonic sequence number, followed by the interleaved float32 PCM.

Type 2 is now-playing metadata, TLV-encoded, where each entry is a 2-byte tag, a 2-byte length, and
a value. The tags we identified are `0x0001` for the Plex PMS machineIdentifier, `0x0010` for the
title, `0x0011` for the artist, `0x0012` for the album, `0x0013`, `0x0014`, and `0x0015` for Plex
ratingKeys, and `0x0021` for what looks like the duration. A few tags are still unconfirmed.

The receiver side is the interesting part. When a node becomes a sink, the log shows it open an
xita receiver and lock onto the sender:

```
SnapjackBridge: Start receiving audio on port 5000
Xita: bound to 0.0.0.0:5000
Xita: Locked to source 192.168.1.20:49437
Xita: sender: 44100 Hz, 2 ch, period 1024
Xita: 44100 -> 44100 Hz, 2 ch, ratio 1.000000, target delay 6615 frames
Xita: Locked ratio=0.999896 err=+141.3 fill=6896 underruns=0 missing=0 dropped=0 phase=47.2ms net=47.2ms anchor=167ms
```

That is a phase-locked loop with an async resampler. The receiver nudges a playback `ratio` (around
1.0 plus or minus a few hundred parts per million) to keep its jitter buffer (`fill`) centered and
its playback phase locked to the stream's clock (the `phase`, `net`, and `anchor` values in tens of
milliseconds). The `target delay` of 6615 frames is about 150 ms, which is the configured buffer.
This is what keeps every sink sample-accurate.

## Open questions

- The exact offsets of the sequence number versus the cumulative frame index in the type-1 header
  are inferred from how they increment, and should be confirmed against more samples or the binary.
- How the receiver maps the 8-byte type-0 anchor and `sentAt` onto a shared wall clock is not
  worked out (NTP-like, monotonic, the epoch and units of the 8-byte anchor).
- The meaning of xita type-2 tags `0x0002`, `0x0020`, and `0x0021`, and the full tag dictionary.
- Where the sink's receive port (5000) gets agreed. Candidates are a Companion route, a WebSocket
  message we have not captured yet, or something derived from discovery or the device list. Capture
  the exact moment a group forms, with full host capture, to find this handshake.
- The multicast and mesh xita fallback. The binary mentions mirroring outbound xita audio to a
  multicast group to help on networks where multicast is blocked, and a multicast option on port
  9999. Our runs were unicast, so this path is unexercised.
- The exact roles of TCP 2000 and UDP 45290.
- The `Hello.capabilities` vocabulary (always null so far) and how a node advertises that it is a
  sink, a leader, or Plex-capable.
- Non-Plex sources, such as AirPlay or a line-in into a node, which presumably force xita PCM even
  for content a sink could not fetch itself. Not yet captured.

## Reproducing the captures

On Linux, first let tcpdump capture without root, one time:

```bash
sudo setcap cap_net_raw,cap_net_admin+eip /usr/bin/tcpdump
```

Install tshark for offline analysis (WebSocket reassembly, following streams, and so on):

```bash
sudo dnf install -y wireshark-cli      # or: apt install tshark
```

Run a capture, pointing it at your interface and the other node:

```bash
IFACE=eth0 PEER=<other-node-ip> ./capture.sh
```

Then, in Plexamp, form a group that includes the local node, start playback and let it run for 20
to 30 seconds (do not skip this, an idle group produces no xita), nudge the group volume, skip a
track, and ungroup. Press Ctrl-C to stop. Each run is saved under
`~/caldera-capture/run-<timestamp>/` with the pcap, a tail of the Caldera log during the run (line
it up by timestamp), and before/after snapshots of `devices.json`, `state.json`, and the socket
list.

Some analysis one-liners:

```bash
PCAP=~/caldera-capture/run-*/traffic.pcap

# discovery beacons (JSON)
tshark -r $PCAP -Y 'udp.port==44201' -T fields -e data | head -1 | xxd -r -p

# mesh control messages (WebSocket TEXT)
tshark -r $PCAP -Y 'tcp.port==1998 && websocket.opcode==1' -T fields -e ip.src -e websocket.payload.text

# find the xita PCM flow (high-bandwidth UDP to the negotiated port)
tshark -r $PCAP -Y "ip.addr==<peer> && udp" -T fields -e udp.srcport -e udp.dstport -e udp.length \
  | awk '{c[$1"->"$2]++; b[$1"->"$2]+=$3} END{for(k in c) print c[k]" pkts "b[k]"B "k}' | sort -rn

# xita packet headers (first 32 bytes)
tshark -r $PCAP -Y 'udp.dstport==5000' -T fields -e udp.payload | head -6 | cut -c1-64
```

One privacy note. Captures contain Plex identifiers, and the EventSource exposes what you are
playing. `preferences.json` and `devices.json` contain a Plex auth token, so never commit raw
config or pcaps; the `.gitignore` keeps them out. The sample data in this repo has tokens, account
hashes, addresses, and track names replaced with placeholders.

## References

- Caldera Music: <https://caldera.homes/music/>
- "Plexamp Updates and Caldera Music", the Plex Labs forum announcement:
  <https://forums.plex.tv/t/plexamp-updates-and-caldera-music/939563>
- Snapcast, the open-source project that Snapjack resembles and a useful conceptual reference:
  <https://github.com/snapcast/snapcast>

As of mid-2026 there was no public Caldera or Snapjack spec, SDK, or open-source commitment, and
third-party requests for the protocol on the Plex forum went unanswered.

## Notes for implementers

To make a third-party player a sink in a Caldera group, which is the main goal for Music Assistant's
`plex_connect` provider, it needs to:

1. Already be a Plex Companion player: advertise over GDM, serve HTTP on 32500, and report
   `provides=client,player,pubsub-player`. Music Assistant's `plex_connect` already does this.
2. Advertise a Snapjack discovery beacon on 224.0.0.234:44201 once a second, with its own uuid,
   companionPort, and a mesh control port.
3. Run a Snapjack mesh WebSocket node on that port: answer `Hello`, emit `SetNodeState` (volume and
   EQ) and `MeshUpdate`, honour `ping`, and accept `SetSinksForSource` and `SetSinkVolume`.
4. Accept grouping via either the `setSinksForSource` Companion route or the WebSocket message. When
   this node's uuid appears in a source's sinks, it becomes a sink for that source.
5. Run an xita receiver: negotiate or expose a receive port, accept the "znjb" packets, decode the
   float32 PCM, and run a clock-locked resampler to stay in sync, or bridge the received PCM into the
   host player's pipeline. For Music Assistant that means exposing it as a stream URL via
   `mass.streams`.
6. Optionally publish an EventSource state stream so it mirrors and participates in now-playing.

Acting as a leader additionally means fetching and decoding from Plex and running an xita
`LiveSender` to each sink. That is heavier and secondary to the sink role.

The hardest part is the xita receiver and the clock discipline. The closest existing reference is
Music Assistant's snapcast provider, since Snapjack is Snapcast-like in spirit.
