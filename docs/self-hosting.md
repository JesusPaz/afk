# Run your own AFK server

AFK doesn't come with a server. The Mac and the iPhone never talk to each other
directly; both connect out to a small relay that you run. Paste its address into
**Connection** on the Mac and the invitation QR carries it to the iPhone.

## What the server does

- **Forwards encrypted traffic.** The Mac and the iPhone open a TLS 1.3 session
  through the relay, end to end. The relay passes opaque bytes along and cannot read
  your terminals, keystrokes or session names.
- **Routes and pairs.** It keeps the Mac's and each iPhone's routing credentials so
  they can find each other, and holds the one-time pairing invitation.
- **Stores little.** PostgreSQL holds device names, device IDs, token hashes and, with
  push notifications on, each iPhone's Apple device token. The
  relay sees connection metadata: IP addresses, timing and traffic volume.
- **Never runs anything.** Shells live on the Mac. The Mac decides who may see or type
  into each session; the relay cannot grant that.

See [security](security.md) for the full boundary.

## What you need

- A host that can run a container and reach PostgreSQL. The relay creates its tables
  on start.
- A public **HTTPS** address with WebSocket support, for example a reverse proxy or
  a Cloudflare tunnel in front of the relay. A physical iPhone refuses plain HTTP;
  `http://127.0.0.1:8787` only works on the Mac itself and its simulator.

## Run it

The image `ghcr.io/jesuspaz/afk-relay` is published for amd64 and arm64 with every
release. Use the tag of the AFK version you run, for example `v0.1.0-rc.21`.

```yaml
# compose.yaml
services:
  postgres:
    image: postgres:18.4-alpine@sha256:9a8afca54e7861fd90fab5fdf4c42477a6b1cb7d293595148e674e0a3181de15
    environment:
      POSTGRES_USER: afk
      POSTGRES_PASSWORD: ${AFK_DATABASE_PASSWORD:?required}
      POSTGRES_DB: afk
    volumes:
      - postgres:/var/lib/postgresql
  relay:
    image: ghcr.io/jesuspaz/afk-relay:v0.1.0-rc.21
    environment:
      DATABASE_URL: postgres://afk:${AFK_DATABASE_PASSWORD}@postgres:5432/afk
    ports:
      - "127.0.0.1:8787:8787"   # put your HTTPS proxy in front of this
    depends_on: [postgres]
    read_only: true
    cap_drop: [ALL]
    security_opt: ["no-new-privileges:true"]
volumes:
  postgres:
```

| Variable | Default | |
| --- | --- | --- |
| `DATABASE_URL` | required | PostgreSQL connection string |
| `AFK_LISTEN` | `0.0.0.0:8787` in the image | Address the relay listens on |
| `AFK_APNS_KEY_FILE` | none | Path of the APNs `.p8` key; see below |
| `AFK_APNS_KEY_ID` | none | The key's 10-character ID |
| `AFK_APNS_TEAM_ID` | none | Your 10-character Apple team ID |
| `AFK_APNS_TOPIC` | `com.jesuspaz.afk.ios` | Bundle ID of the iPhone app |
| `AFK_CLIENT_IP_HEADER` | none | Header with the caller's address, such as `CF-Connecting-IP` behind Cloudflare. Without it, everyone behind your proxy shares one budget of 30 requests a minute, so a stranger can lock you out. Set it only if your proxy always overwrites that header and the relay is not reachable around it |
| `AFK_REGISTRATION` | `open` | Set to `closed` once your Mac is connected: strangers can no longer register hosts and use up the 64 host slots. Pairing phones keeps working; open it again to add a Mac |

Check it from outside: `curl https://your-server/readyz` answers when the relay and
its database are ready. Keep `/metrics` private; it is meant for your own monitoring.

## Push notifications

Optional: they tell a closed iPhone app that a bot asked or reported something, without
saying what. Without them everything else works. Apple only accepts pushes from the team
that signs the app, so you need your own build of AFK or the key of whoever signs yours.

1. In your Apple Developer account, turn on **Push Notifications** for the app's
   identifier and create its App Store provisioning profile again.
2. Under **Keys**, create one with **Apple Push Notifications service (APNs)**, for both
   the sandbox and production environments. Download the `.p8` file (Apple offers it only
   once) and note its key ID.
3. Mount the file read-only in the relay, readable by user `65532`, and set the three
   variables. Keep it out of images, repositories and logs.
4. Restart the relay. Its first log line says `push=true`. If the settings are wrong it
   says `push notifications are off` with the reason, and terminals keep working.
5. Open AFK on a trusted iPhone once, so it registers with the relay.

The relay must reach `api.push.apple.com` on port 443, and `api.sandbox.push.apple.com`
for development builds of the app.

## Connect the Mac

1. On the Mac, open **Connection**, paste `https://your-server` and choose
   **Connect to server**.
2. Pair the iPhone from **Devices**. The phone shows the server address before you
   confirm, so check it is yours.

Changing the server later disconnects every paired device; pair them again on the
new one.
