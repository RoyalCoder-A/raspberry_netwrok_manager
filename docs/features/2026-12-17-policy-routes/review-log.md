# Review log — Policy routes

## Implementer-reported deviations (input to round 1)
- WP1: ip batch cleanup uses `rule flush priority P` and a placeholder replace/flush/replace/del sequence per table, so the batch can't fail on cleanup (`-force` still exits non-zero).
- WP1: the OpenVPN `mark` is written in decimal (`mark 21248`). An uploaded `mark` is dropped, not rejected.
- WP1: the Internet destination also excludes 224.0.0.0/4 and 255.255.255.255/32. Overlapping subnets are merged.
- WP1: `dns_out` skips local destinations.
- WP1: the hotspot accessor is `subnets()`, which includes the enabled flag.
- WP1: a route that only partly resolves stays `active` and its detail names the missing part.
- WP1: `futures_util::lock::Mutex` serializes reconciles.
- WP2: one async mutex covers all three units. Per-job timeout 8 s.
- WP3: the model class is `PolicyRoute`, to avoid a clash with Flutter's `Route`.

## Round 1
| ID | Sev | Location | Issue | Status |
|----|-----|----------|-------|--------|
| R1 | major | core/routing/render.rs (dns_out), route_edit_page.dart, README | This Pi + VPN + kill switch + DNS default can deadlock the tunnel's own `remote` lookup; `persist-tun` defeats the "kill switch off" workaround | OPEN |
| R2 | major | core/routing/model.rs, render.rs, route_edit_page.dart | The Hotspot destination can't work: NetworkManager's shared-mode `reject` is final | OPEN |
| R3 | minor | core/routing/render.rs | A CIDR source without iif lets a hotspot client spoof its way past isolation | OPEN |
| R4 / V1 | major | core/hotspot/firewall.rs | The ct mark exemption outlives the route, so existing flows keep bypassing isolation (duplicates merged) | OPEN |
| O1 | minor | core/routing/mod.rs | A load that keeps failing is retried every 5 s | OPEN |
| O2 | minor | core/routing/mod.rs, server net | sysctl unit runs every 30 s even when unchanged | OPEN |
Verdicts: reviewer=FAIL, verifier=FAIL, optimizer=FAIL
Fixes applied before round 2: R1 (WP1 dns_out only while the target is up; WP3 no This Pi DNS prefill, plus a warning; WP2 README persist-tun), R2 (destination removed: core 400, app, README), R3 (mark_pre returns for spoofed hotspot ingress), R4/V1 (hotspot `route_allowed` chain: packet mark for the original direction, ct mark for replies), O1 (failed text remembered; loop logs deduplicated), O2 (`forwarding_enabled` check).

## Round 2
| ID | Sev | Location | Issue | Status |
|----|-----|----------|-------|--------|
| R1 | major | render.rs dns_out, route_edit_page.dart, README | This Pi DNS deadlock | FIXED (round 2); persist-tun case documented and accepted |
| R2 | major | model.rs, render.rs, app | Hotspot destination unworkable | FIXED (round 2), removed from the contract |
| R3 | minor | render.rs mark_pre | Spoofed hotspot source | FIXED (round 2) |
| R4 / V1 | major | hotspot/firewall.rs | ct mark outlives the route | FIXED (round 2), `route_allowed` chain |
| O1 | minor | routing/mod.rs, main.rs | Failed load retried every 5 s | FIXED (round 2) |
| O2 | minor | routing/mod.rs, net/routing.rs | sysctl rerun every 30 s | FIXED (round 2) |
No new findings.
Verdicts: reviewer=PASS, verifier=PASS, optimizer=PASS

## Post-deploy fix (round 3)
| ID | Sev | Location | Issue | Status |
|----|-----|----------|-------|--------|
| D1 | blocker | core/routing/render.rs | On the Pi, nft 1.1.3 rejects `chain fwd` (a keyword), so routes never load. Fix: chains renamed to `rt_*`. Loading verified with nft 1.1.3 and iproute2 6.15 in Docker | FIXED |
| D2 | minor | core/routing/mod.rs | The error text alternated between two forms, so the log dedupe failed. Fix: the original error is stored and returned unchanged | FIXED |
Verdict: reviewer=PASS (round 3)
