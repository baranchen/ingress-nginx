# Changelog

### controller-v1.30.9 (Community Fork)

Security update of the community-maintained fork of ingress-nginx: NGINX upgraded from 1.30.8 to 1.30.9 (stable), released upstream on 2026-12-09.

* Upgrade NGINX from 1.30.8 to 1.30.9 (stable)
* Update nginx tarball SHA256 hash for 1.30.9
* Rename 33 nginx patches to 1.30.9 naming (contents unchanged; `00_drop-alias-root.patch` carries no version and is untouched)
* Update TAG, NGINX_BASE, Helm chart and deploy manifests to v1.30.9

### NGINX version highlights (1.30.8 → 1.30.9):

Security fixes relevant to ingress-nginx (all six are rated medium by NGINX; there are no other changes in 1.30.9):

* CVE-2026-137663 (medium, NGINX official): use-after-free when a subrequest was created while the request body was being discarded, allowing an unauthenticated remote attacker to restart a worker process. It needs a feature that issues subrequests (SSI, mirror, auth_request, addition). The default configuration does not enable any of them; deployments that enable the `mirror-*` or `auth-url` (external auth) annotations on an Ingress are affected.
* CVE-2026-141128 (medium, NGINX official): segmentation fault with TLSv1.3 when a connection switched to the keepalive state with a pending write operation (a TLS 1.3 post-handshake message such as a client KeyUpdate while the socket send buffer is full), allowing an unauthenticated remote attacker to restart a worker process. TLS is the default configuration, so default deployments are theoretically affected, but the trigger needs a specific timing; plain-HTTP-only listeners are not affected.
* CVE-2026-141132 (medium, NGINX official): buffer overflow when the `underscores_in_headers` directive is used while proxying a specially crafted request to FastCGI, SCGI or uwsgi backends. The default configuration is not affected (`enable-underscores-in-headers: false`); it additionally needs a FastCGI backend, which requires the explicit `backend-protocol: "FCGI"` annotation.
* CVE-2026-141133 (medium, NGINX official): uninitialized worker memory disclosed via `$document_root` when the `root` or `alias` directives used variables that might contain null characters. Not affected: this fork's `00_drop-alias-root.patch` removes the `root`/`alias` directives from the build, so they cannot be configured at all (upstream is affected only when `root`/`alias` use variables that might contain null characters).
* CVE-2026-141135 (medium, NGINX official): use-after-free with HTTP/3 when OCSP stapling (`ssl_stapling`) or client-certificate OCSP validation (`ssl_ocsp`) is enabled. Not a default code path: the controller template does not enable HTTP/3 (`listen ... quic`/`http3`) or `ssl_stapling`; its `enable-ocsp` option is Lua-based stapling that does not use those directives.
* CVE-2026-141138 (medium, NGINX official): buffer overflow while processing a specially crafted mp4 file with `ngx_http_mp4_module`. Not affected: this fork does not compile `ngx_http_mp4_module` (no `--with-http_mp4_module`), so the `mp4` directive is unavailable.

### Upgrade scope

Upstream changed 13 files between 1.30.8 and 1.30.9, all security fixes with no other entries in CHANGES: `CHANGES`, `CHANGES.ru`, `src/core/nginx.h` (version), `src/core/ngx_file.c` (CVE-2026-141133), `src/event/ngx_event_openssl.c` (CVE-2026-141128), `src/event/ngx_event_openssl_cache.c`, `src/event/quic/ngx_event_quic.c` and `src/event/quic/ngx_event_quic_streams.c` (CVE-2026-141135), `src/http/modules/ngx_http_mp4_module.c` (CVE-2026-141138), `src/http/ngx_http_request.c` (CVE-2026-137663), `src/http/ngx_http_upstream.c`, `src/stream/ngx_stream_proxy_module.c` and `src/http/ngx_http_variables.c`.

Three of the fixed files are also touched by the 34 nginx patches carried in this fork: `src/http/ngx_http_upstream.c` (patches 09, 16, 29), `src/stream/ngx_stream_proxy_module.c` (patches 03, 04, 09, 34) and `src/event/ngx_event_openssl.c` (patches 25, 26, 27). The upstream fixes and the patches touch different hunks of these files, so no patch needed a rebase: all 34 apply in order on both the 1.30.8 and the 1.30.9 tree with no failures, and `diff -rq` of the two patched trees equals the upstream diff exactly (13 files). Eight patches (09, 10, 11, 15, 18, 23, 29, 32) apply 18 hunks with fuzz, identically on both trees. This fuzz is pre-existing in the baseline, not introduced by this upgrade: it is the same on the 1.30.8 tree the released v1.30.8 build was made from, and with fuzz disabled (`patch -F 0`) application stops at patch 09 on both trees. Third-party module versions are unchanged.

### Rollback

* Helm: `helm rollback <release> <previous-revision>` (or reinstall with `controller.image.tag=v1.30.8`).
* Harbor (only if the v1.30.8 images need to be re-published): `TAG=v1.30.8 WITH_LATEST=0 sh ci/publish-harbor.sh`.

**Full Changelog**: https://github.com/baranchen/ingress-nginx/compare/v1.30.8...v1.30.9
