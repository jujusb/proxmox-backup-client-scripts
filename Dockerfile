# Proxmox Backup Client is only published as an amd64 static build.
# This image bundles it so it can run on an arm64/aarch64 host through the
# kernel's qemu-x86_64 binfmt emulation (see run.sh / README notes).

# Fetch stage runs natively on the build host (no emulation needed) and only
# downloads + extracts the static binaries from the Proxmox repository.
FROM --platform=$BUILDPLATFORM debian:trixie AS fetch

ARG PBS_REPO="https://download.proxmox.com/debian/pbs-client"
ARG PBS_DIST="trixie"

RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends ca-certificates curl binutils xz-utils zstd; \
    rm -rf /var/lib/apt/lists/*; \
    curl -fsSL "${PBS_REPO}/dists/${PBS_DIST}/main/binary-amd64/Packages" -o /tmp/Packages; \
    entry="$(awk 'BEGIN{RS="";FS="\n"} /^Package: proxmox-backup-client-static/ {fn="";ver=""; for(i=1;i<=NF;i++){ if($i ~ /^Filename: /){fn=$i; sub(/^Filename: /,"",fn)} if($i ~ /^Version: /){ver=$i; sub(/^Version: /,"",ver)} } if(fn!="") print ver" "fn}' /tmp/Packages | sort -V | tail -n1)"; \
    ver="${entry%% *}"; file="${entry#* }"; \
    echo "Fetching proxmox-backup-client-static ${ver}"; \
    curl -fsSL "${PBS_REPO}/${file}" -o /tmp/pbs-client.deb; \
    mkdir -p /out; \
    member="$(ar t /tmp/pbs-client.deb | grep -E '^data\.tar' | head -n1)"; \
    case "$member" in \
        *.xz)  ar p /tmp/pbs-client.deb "$member" | tar -xJf - -C /out ;; \
        *.zst) ar p /tmp/pbs-client.deb "$member" | tar --zstd -xf - -C /out ;; \
        *.gz)  ar p /tmp/pbs-client.deb "$member" | tar -xzf - -C /out ;; \
        *)     ar p /tmp/pbs-client.deb "$member" | tar -xf - -C /out ;; \
    esac

# Final image must be amd64 because the bundled client is an x86_64 binary.
FROM --platform=linux/amd64 debian:trixie

COPY --from=fetch /out/usr/bin/proxmox-backup-client /usr/local/bin/proxmox-backup-client
COPY --from=fetch /out/usr/bin/pxar /usr/local/bin/pxar
# The static client still needs a CA bundle for TLS to the PBS.
COPY --from=fetch /etc/ssl/certs /etc/ssl/certs

WORKDIR /app
COPY proxmox-backup-client.sh backup-job.sh /app/

ENV ENV_FILE=/config/.env \
    LOG_DIR=/logs

ENTRYPOINT ["/app/backup-job.sh"]
CMD ["run", "--foreground"]
