# syntax=docker/dockerfile:1

# This official edge base supplies patched Perl 5.44 and matching XS modules.
ARG ALPINE_IMAGE=alpine:edge@sha256:020dfcbaaf4cc1078bf2d9c7ba31a8466e334061dcd2f248001d68f79e52c000
FROM ${ALPINE_IMAGE} AS imapsync-source

ADD --checksum=sha256:34b7ed8e0948b3f9ccac0318333b726a7263e134784eee6eab429639808b7822 \
    https://github.com/imapsync/imapsync/archive/93654c6025ff7814f983ab74dd300f9bed9282d9.tar.gz \
    /tmp/imapsync.tar.gz
RUN tar -xzf /tmp/imapsync.tar.gz -C /tmp \
    && install -Dm755 /tmp/imapsync-93654c6025ff7814f983ab74dd300f9bed9282d9/imapsync /usr/local/bin/imapsync

FROM ${ALPINE_IMAGE} AS zlib-build

RUN apk add --no-cache alpine-sdk python3 py3-pip
WORKDIR /src/zlib-ng-compat
COPY packaging/ telemetry/requirements.lock /src/
RUN abuild-keygen -a -n \
    && cp /root/.config/abuild/*.rsa.pub /etc/apk/keys/ \
    && REPODEST=/packages abuild -F -r \
    && cp /packages/*/*/zlib-ng-compat-*.apk /zlib-ng-compat.apk \
    && cd /src/posix-shell \
    && REPODEST=/packages abuild -F -r \
    && cp /packages/*/*/posix-shell-*.apk /posix-shell.apk \
    && cd /src/telemetry-python \
    && REPODEST=/packages abuild -F -r -K \
    && cp /packages/*/*/imap-telemetry-python-*.apk /imap-telemetry-python.apk \
    && python3 -c 'import sys, sysconfig; assert sys.version_info[:3] == (3, 14, 10); assert sysconfig.get_config_var("SOABI").startswith("cpython-314-")' \
    && PYTHONHOME=/src/telemetry-python/pkg/imap-telemetry-python/usr/lib/imap-telemetry-python \
       PYTHONPATH=/usr/lib/python3.14/site-packages \
       LD_LIBRARY_PATH=/src/telemetry-python/pkg/imap-telemetry-python/usr/lib/imap-telemetry-python/lib \
       PATH="/src/telemetry-python/pkg/imap-telemetry-python/usr/lib/imap-telemetry-python/bin:$PATH" \
       python3 -m pip install --no-cache-dir --no-compile --require-hashes \
        --target /python-packages -r /src/requirements.lock

FROM ${ALPINE_IMAGE} AS runtime

COPY --from=zlib-build /etc/apk/keys/ /etc/apk/keys/
COPY --from=zlib-build /zlib-ng-compat.apk /tmp/zlib-ng-compat.apk
COPY --from=zlib-build /posix-shell.apk /tmp/posix-shell.apk
COPY --from=zlib-build /imap-telemetry-python.apk /tmp/imap-telemetry-python.apk
# zlib-ng supplies the same libz ABI without zlib's vulnerable gz_vacate code.
# Keep the replacement as an APK so the SBOM records its real name and version.
RUN apk add --no-cache --force-non-repository /tmp/zlib-ng-compat.apk \
    && apk del zlib \
    && apk upgrade --no-cache \
    && apk add --no-cache --force-non-repository \
        'libcrypto3>3.5.9-r2' \
        'libssl3>3.5.9-r2' \
        bash \
        ca-certificates \
        coreutils \
        perl \
        perl-digest-hmac \
        perl-encode-imaputf7 \
        perl-file-copy-recursive \
        perl-file-tail \
        perl-io-socket-inet6 \
        perl-io-socket-ssl \
        perl-io-tee \
        perl-mail-imapclient \
        perl-ntlm \
        perl-readonly \
        perl-regexp-common \
        perl-sys-meminfo \
        perl-term-readkey \
        perl-test-simple \
        perl-unicode-string \
        procps-ng \
        /tmp/imap-telemetry-python.apk \
    && apk add --no-cache --force-non-repository /tmp/posix-shell.apk \
    && apk del busybox busybox-binsh ssl_client \
    && rm /tmp/zlib-ng-compat.apk /tmp/posix-shell.apk /tmp/imap-telemetry-python.apk \
    && apk info --exists zlib-ng-compat \
    && apk info | perl -ne 'die "unexpected zlib or BusyBox package\n" if /^zlib$/ || /^busybox(?:-|$)/ || /^ssl_client$/' \
    && apk info | perl -ne 'die "unexpected SQLite APK in runtime\n" if /sqlite/i' \
    && test ! -e /usr/lib/libsqlite3.so.0 \
    && test "$(readlink /bin/sh)" = /bin/bash \
    && /bin/sh -ec 'test "$((180 - 1))" -eq 179; date +%s >/dev/null; sleep 0'

COPY --from=imapsync-source /usr/local/bin/imapsync /usr/local/bin/imapsync
COPY --from=zlib-build /python-packages /opt/otel
COPY telemetry/runner.py telemetry/requirements.lock telemetry/ImapTelemetry.pm /opt/telemetry/
ARG BUILD_REVISION=unknown
ENV PATH=/usr/lib/imap-telemetry-python/bin:$PATH \
    PYTHONPATH=/opt/otel \
    SERVICE_VERSION=2.314-${BUILD_REVISION}
RUN --mount=type=bind,source=telemetry,target=/tmp/telemetry-tests,readonly \
    perl -e 'die "Perl 5.44 or newer required\n" unless $^V ge v5.44.0' \
    && perl -e 'my @rss = qx{ps -o rss -p $$}; shift @rss; die "ps RSS check failed\n" unless @rss == 1 && $rss[0] =~ /^\s*\d+\s*$/' \
    && perl -MCompress::Zlib -e 'die "compression round trip failed" unless Compress::Zlib::uncompress(Compress::Zlib::compress("imapsync")) eq "imapsync"' \
    && imapsync --version \
    && imapsync --help >/dev/null \
    && python3 -c 'import importlib.util, sys; assert sys.version_info[:3] == (3, 14, 10); assert importlib.util.find_spec("_sqlite3") is None; assert importlib.util.find_spec("sqlite3") is None; assert importlib.util.find_spec("dbm.sqlite3") is None; from opentelemetry.exporter.otlp.proto.http.trace_exporter import OTLPSpanExporter; from opentelemetry.sdk._logs import LoggerProvider; from opentelemetry.instrumentation.logging.handler import LoggingHandler; from opentelemetry.sdk.metrics import MeterProvider' \
    && if command -v sqlite3 >/dev/null 2>&1; then echo "unexpected SQLite CLI in runtime" >&2; exit 1; fi \
    && printf '%s\n' 'import sys; assert sys.version_info[:3] == (3, 14, 10); print(sys.version_info[:3])' | python3 - \
    && PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s /tmp/telemetry-tests -p 'test_*.py'

USER root

ARG QB_SOURCE_COMMIT=unknown
ENV QB_SOURCE_COMMIT=${QB_SOURCE_COMMIT}

ENV IMAP1_HOST="imap.mail.yahoo.com" \
    IMAP1_USER="" \
    IMAP1_PASSWORD="" \
    IMAP2_HOST="imap.gmail.com" \
    IMAP2_USER="" \
    IMAP2_PASSWORD=""

RUN printf '%s\n' \
    '#!/bin/sh' \
    'set -eu' \
    '' \
    ': "${IMAP1_HOST:?IMAP1_HOST is required}"' \
    ': "${IMAP1_USER:?IMAP1_USER is required}"' \
    ': "${IMAP1_PASSWORD:?IMAP1_PASSWORD is required}"' \
    ': "${IMAP2_HOST:?IMAP2_HOST is required}"' \
    ': "${IMAP2_USER:?IMAP2_USER is required}"' \
    ': "${IMAP2_PASSWORD:?IMAP2_PASSWORD is required}"' \
    '' \
    'exec imapsync \' \
    '  --host1 "$IMAP1_HOST" \' \
    '  --user1 "$IMAP1_USER" \' \
    '  --password1 "$IMAP1_PASSWORD" --ssl1 \' \
    '  --host2 "$IMAP2_HOST" \' \
    '  --user2 "$IMAP2_USER" \' \
    '  --password2 "$IMAP2_PASSWORD" --ssl2 \' \
    '  --delete1 --expunge1 \' \
    '  --automap \' \
    '  --nofoldersizesatend \' \
    '  --nofoldersizes \' \
    '  --nocompress1 \' \
    '  --nocompress2' \
    > /usr/local/bin/run-imapsync \
    && chmod +x /usr/local/bin/run-imapsync

RUN printf '%s\n' \
    '#!/bin/sh' \
    'set -eu' \
    '' \
    'if [ "${OPENWOOF_INGEST_KEY_FILE+x}" = x ]; then' \
    '  exec python3 /opt/telemetry/runner.py' \
    'fi' \
    '' \
    'while true; do' \
    '  start="$(date +%s)"' \
    '  /usr/local/bin/run-imapsync' \
    '  end="$(date +%s)"' \
    '  elapsed=$((end - start))' \
    '  sleep_for=$((180 - elapsed))' \
    '' \
    '  if [ "$sleep_for" -gt 0 ]; then' \
    '    sleep "$sleep_for"' \
    '  fi' \
    'done' \
    > /usr/local/bin/run-loop \
    && chmod +x /usr/local/bin/run-loop

COPY docker/qb-health-server.pl /usr/local/bin/qb-health-server
COPY docker/qb-entrypoint.sh /usr/local/bin/qb-entrypoint
RUN chmod 0755 /usr/local/bin/qb-health-server /usr/local/bin/qb-entrypoint

EXPOSE 8080
HEALTHCHECK --interval=30s --timeout=5s --start-period=60s --retries=3 \
    CMD ["/usr/bin/perl", "/usr/local/bin/qb-health-server", "--probe"]

ENTRYPOINT ["/usr/local/bin/qb-entrypoint"]
