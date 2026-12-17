# Review log: OpenVPN configs

## Round 1
| ID | Sev | Location | Issue | Status |
|----|-----|----------|-------|--------|
| R1 | major | core/src/vpn/sanitize.rs:553-565, :324-328 | Default-route block bypassable via inet_aton short forms (`route 0 0`, `128.0`) in uploaded config, and via pushed `route 0 0` / `route-ipv6 0::/0` / `::0/0` past prefix pull-filters | FIXED (round 2 to confirm) |
| R2 / V1 | minor | core/src/vpn/sanitize.rs:434-515, :335-341 | Lines ≥ 256 bytes (or > 16 params) are fatal in OpenVPN; accepted at upload, so every connect fails. Generated `http-proxy`/`auth-user-pass` tail lines can exceed the limit too | FIXED (round 2 to confirm) |
| R3 | minor | core/src/vpn/sanitize.rs:329 | OpenVPN 2.6+ `dns` push is not filtered (plan: DNS pushes dropped) | FIXED (round 2 to confirm) |
| V2 | minor | backend/README.md:343-363 | OpenVPN checklist splits the free-interface checklist; the "Accepted risk" paragraph moved into the OpenVPN subsection | FIXED (round 2 to confirm) |
| L1 | minor | frontend/lib/features/vpn/vpn_controller.dart:210 | (optimizer side note) A manual reload doesn't restart polling after the 60 s series expired; the doc comment says it does | FIXED (round 2 to confirm) |
Verdicts: reviewer=FAIL, verifier=FAIL, optimizer=PASS

## Round 2
| ID | Sev | Location | Issue | Status |
|----|-----|----------|-------|--------|
| R1 | major | core/src/vpn/sanitize.rs | Default-route bypass (uploaded config, simple pushed forms) | RESOLVED |
| R2 / V1 | minor | core/src/vpn/sanitize.rs | Line length / token limits | RESOLVED |
| R3 | minor | core/src/vpn/sanitize.rs | `dns` push filter | RESOLVED |
| V2 | minor | backend/README.md | Checklist placement | RESOLVED |
| L1 | minor | frontend/lib/features/vpn/vpn_controller.dart | Reload restarts polling | RESOLVED |
| V3 | minor | backend/README.md:175, :187-188 | README doesn't match sanitizer (rejected route forms, off-by-one limit, tail list) | RESOLVED (round 3) |
| R4 | major | core/src/vpn/sanitize.rs:322-336, :156 | Pushed options bypass pull-filters via quoting, extra whitespace, IPv6 host-bit clearing, `allow-pull-fqdn` → default route / DNS possible | RESOLVED (round 3). User decision: allow-list + document residual /1–/7 IPv4 risk |
Verdicts: reviewer=FAIL, verifier=FAIL, optimizer=PASS

## Round 3
| ID | Sev | Location | Issue | Status |
|----|-----|----------|-------|--------|
| V3 | minor | backend/README.md | README vs sanitizer mismatch | RESOLVED |
| R4 | major | core/src/vpn/sanitize.rs PULL_FILTERS | Pushed-option filter bypass (quoting/whitespace/IPv6/fqdn) | RESOLVED |
| V4 | major | core/src/vpn/sanitize.rs:385-424; README.md:211 | Backslash inside the first token (`r\edirect-gateway def1`, `rout\e 0.0.0.0 0.0.0.0`, `d\hcp-option`) passes all prefix filters, then is unescaped by parse_line → default gateway / DNS | FIXED (confirmed round 4) |
Verdicts: reviewer=PASS, verifier=FAIL, optimizer=PASS

## Round 4
| ID | Sev | Location | Issue | Status |
|----|-----|----------|-------|--------|
| V4 | major | core/src/vpn/sanitize.rs PULL_FILTERS | Escape inside the first token | RESOLVED (first-letter catch-alls `r`/`d`/`b`) |
Verdicts: reviewer=PASS, verifier=PASS, optimizer=PASS

Note (reviewer, not a finding): on OpenVPN 2.6 an escape like `r\edirect-gateway` is a "Bad backslash usage" parse error, so the whole pushed line is discarded; the doc comment/README wording ("parses as redirect-gateway") overstates the 2.6 behavior. The filter stays as defense in depth.
