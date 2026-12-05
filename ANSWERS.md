# Answers

## Q1 — Migrating ~40 Ingresses from ingress-nginx to Gateway API with no downtime

**Approach: run both side by side, move traffic hostname by hostname, keep nginx as the rollback.**

1. **Inventory.** Export all Ingresses and group them by the nginx annotations they use
   (rewrites, auth-url, rate limits, snippets, canary, timeouts). Plain host/path rules map
   directly to `HTTPRoute`; annotations are the risk. Use `ingress2gateway` for drafts, and
   review each one by hand.
2. **Install a Gateway implementation next to nginx**, with its own LoadBalancer IP. Add
   `GatewayClass`, a platform-owned `Gateway` with TLS (cert-manager), and `ReferenceGrant`s.
3. **Migrate one low-risk app at a time.** Test against the new IP with `curl --resolve`, and
   compare status codes, headers and latency with nginx.
4. **Cut over DNS per hostname**, with TTLs lowered beforehand. Rollback is pointing DNS back.
5. Do the annotation-heavy apps last. Remove nginx only after its logs show zero traffic.

**What I expect to break:**
- Annotations with no 1:1 equivalent (regex rewrites, snippets, external auth, rate limits).
  These become implementation-specific policies, or move into the app.
- Different defaults: timeouts, body size, redirects, client-IP headers.
- Monitoring and alerts built on nginx metrics and log format.
- Long-lived connections (WebSockets, gRPC) draining slowly during cutover.
