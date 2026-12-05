# Answers

## Q1 — Moving ~40 Ingresses from ingress-nginx to Gateway API with no downtime

My approach: run both side by side, move traffic one hostname at a time, and keep nginx
running as the rollback until the very end.

1. **Inventory.** Dump all the Ingresses and sort them by which nginx annotations they use
   (rewrites, auth-url, rate limits, snippets, canary, timeouts). Plain host/path routing maps
   straight to an `HTTPRoute`. The annotations are where the work and the risk are. I'd let
   `ingress2gateway` generate drafts, but I'd check every one by hand.
2. **Install a Gateway implementation next to nginx**, on its own LoadBalancer IP, plus a
   `GatewayClass`, one `Gateway` owned by the platform team with TLS from cert-manager, and
   `ReferenceGrant`s where routes cross namespaces.
3. **Move the simple apps first.** Test each one against the new IP with `curl --resolve` and
   compare status codes, headers and latency against nginx.
4. **Switch DNS per hostname**, after lowering TTLs a day ahead. If something breaks, point DNS
   back.
5. **Do the annotation-heavy apps last.** Only remove nginx once its logs show no traffic for
   a while.

**What I expect to break:**
- Annotations with no direct equivalent (regex rewrites, snippets, external auth, rate
  limits). These end up as implementation-specific policies, or the logic moves into the app.
- Different defaults: timeouts, body size limits, redirects, client IP headers.
- Dashboards and alerts built on nginx metrics and log formats.
- Long-lived connections (WebSockets, gRPC) that take a while to drain during cutover.
