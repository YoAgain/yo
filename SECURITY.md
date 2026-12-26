# Security

Design and threat model: [OyIP](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md), the protocol; [YoIP](core/SPEC.md), what Yo adds. The server is [Oy](https://github.com/chriopter/Oy).

## Protocol

- **Encryption:** libsignal (PQXDH, Double Ratchet, sender keys for groups), sealed sender, zkgroup groups. [§3](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#3-session)
- **Hub sees:** recipient inbox, time, padded size, IP, lookups. [§1](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#1-overview) Of a photo or video: the account that uploaded it, for how many devices it is, and the IP and time of each fetch; one picked for several friends is one file. [§4.3](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#43-storage) For a group Yo sent as one request (when `group_send` is on), the hub sees which accounts receive it together, without storing or logging the set, and not who sent it. [§5.1](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#51-known-limits)
- **Cloudflare** (TLS proxy in front of the hub) sees only IP, time and size from Yo 1.1 on (older apps also send the app's version): every request but those below is sealed to the hub with Oblivious HTTP. It hides what a request is from the proxy, not your IP from the hub. [§4.1](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#41-transport)
- **Outside OHTTP** (in short; the closed lists are linked): photo and video transfers by ticket, hub discovery (Cloudflare sees these as the hub does; media only as ciphertext). Support messages, reports of users, crash and error reports go inside OHTTP; only apps from before may still send them direct. Push wake-ups from the hub to Apple (APNs), Google (FCM) or, on F-Droid builds, the UnifiedPush distributor you chose, such as ntfy: each sees the hub's IP, time, size and your device's push address, no content; UnifiedPush wake-ups are encrypted. Also attestation (when on), the platform's keychain and passkey sync, services' web calls, the list of services with its logos (`api.justyo.app`, only while Settings › Services is open; Cloudflare and the hub see IP and time, no account or app version), links opened in the browser, and the operator's own servers. [§4.1 Outside OHTTP](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#41-transport), [YoIP §4.1](core/SPEC.md#41-transport)
- **Key change:** sending to a contact whose key you checked (safety number, or Your Code scanned) stops until you confirm the new key. [§2](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#2-identity)

## App

- **Sign-up:** name only, no phone or email.
- **Keys:** iOS Keychain, Android Keystore.
- **Backup:** account key, sealed on the hub; opens with passkey or recovery key. [§2.4](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#24-recovery)
- **Attestation:** App Attest, Play Integrity; measured, not enforced. [§4](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#4-net)

## Server

- **Hub** ([Oy](https://github.com/chriopter/Oy)): message content only as ciphertext; deleted on ack, else after 14 days. [§4](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#4-net)
- **Admin:** Cloudflare Access + login, read-only.
- **Services:** end to end with the service's account, **not with a person** (it decrypts what you send it); hashed codes, last 50 items ≤ 7 days. [YoIP §3.5](core/SPEC.md#35-services)

## Reporting

[Private vulnerability reporting](https://github.com/YoAgain/yo/security/advisories/new): part, version, steps. No bounty.
Only the latest release gets fixes.
