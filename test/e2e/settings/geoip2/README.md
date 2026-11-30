GeoLite2-Country-Test.mmdb
===========================

Test fixture for the e2e settings tests in test/e2e/settings/geoip2.go.

Source
------
https://github.com/maxmind/MaxMind-DB/blob/5a0be1c0320490b8e4379dbd5295a18a648ff156/test-data/GeoLite2-Country-Test.mmdb

Upstream commit: 5a0be1c0320490b8e4379dbd5295a18a648ff156
Size:             17952 bytes
SHA256:           cc6a453212072806d86d7f530eac0ed1aefdafb81eab13297fa21cd9457693f5

It is the fake "Country Test Database" shipped with MaxMind-DB for example purposes
only; it contains no real GeoIP data.

Why it is vendored
-----------------
The Geoip2 e2e tests used to wget this file from GitHub while running. Whenever GitHub
was slow or unreachable from the CI runners the download failed, the test failed, and
because the suite runs with --fail-fast the whole e2e job was abandoned. The file is
17 KB, so it is shipped inside the e2e image instead (test/e2e-image/Makefile copies it
next to the OCSP fixtures) and verified against the SHA256 above before use.

License
-------
The MaxMind-DB repository is licensed under the Creative Commons
Attribution-ShareAlike 3.0 Unported License. The upstream LICENSE file follows verbatim.

---

This work is licensed under the Creative Commons Attribution-ShareAlike 3.0
Unported License. To view a copy of this license, visit
http://creativecommons.org/licenses/by-sa/3.0/ or send a letter to Creative
Commons, 444 Castro Street, Suite 900, Mountain View, California, 94041, USA.

Refreshing the fixture
----------------------
    curl -sSL -o test/e2e/settings/geoip2/GeoLite2-Country-Test.mmdb \
      https://raw.githubusercontent.com/maxmind/MaxMind-DB/5a0be1c0320490b8e4379dbd5295a18a648ff156/test-data/GeoLite2-Country-Test.mmdb
    shasum -a 256 test/e2e/settings/geoip2/GeoLite2-Country-Test.mmdb

If the checksum changes, update geoip2TestdataSHA256 in geoip2.go as well.
