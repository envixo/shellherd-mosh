# Throwaway mosh-server for spike (a), plan 04-15. It is never the developer's own server and never runs anywhere but
# a local, disposable container:
#   docker build -t shellherd-mosh-spike native/mosh/spike-server
#   docker run -d --rm --name shellherd-mosh-spike -e AUTHORIZED_KEY="$(cat KEY.pub)" \
#     -p 127.0.0.1:2222:22 -p 127.0.0.1:60001-60010:60001-60010/udp shellherd-mosh-spike
#   ssh -p 2222 shellherd@127.0.0.1 'LANG=C.UTF-8 mosh-server new -p 60001:60010'
# The emulator reaches the published ports over its NAT as 10.0.2.2; adb reverse is TCP only and cannot carry mosh.
#
# The base image is pinned by the same digest as the :remote integration-test sshd. To refresh it:
#   docker pull debian:trixie-slim
#   docker inspect --format '{{index .RepoDigests 0}}' debian:trixie-slim
FROM debian:trixie-slim@sha256:d7e12182ce18b85b93007c1dedf31f2d29e01ccf3182cc4017c709b6259bc132

# Packages come from Debian's signed apt repositories. The test user has no password: sign-in is by key only, and the
# public key arrives at run time through AUTHORIZED_KEY, so no key is baked into the image. glibc provides C.UTF-8
# without a locales package, and mosh-server refuses to start without a UTF-8 locale.
RUN apt-get update \
    && apt-get install -y --no-install-recommends openssh-server mosh procps \
    && rm -rf /var/lib/apt/lists/* \
    && mkdir -p /run/sshd \
    && useradd --create-home --shell /bin/bash shellherd \
    && ssh-keygen -A \
    && printf '%s\n' 'PasswordAuthentication no' 'KbdInteractiveAuthentication no' 'PermitRootLogin no' \
        'AllowUsers shellherd' > /etc/ssh/sshd_config.d/10-shellherd-spike.conf

# Installs AUTHORIZED_KEY for the test user, then runs sshd in the foreground as the container's main process, logging
# to stderr.
RUN printf '%s\n' '#!/bin/sh' 'set -eu' \
        'test -n "${AUTHORIZED_KEY:-}" || { echo "AUTHORIZED_KEY is not set" >&2; exit 1; }' \
        'install -d -m 700 -o shellherd -g shellherd /home/shellherd/.ssh' \
        'printf "%s\n" "$AUTHORIZED_KEY" > /home/shellherd/.ssh/authorized_keys' \
        'chown shellherd:shellherd /home/shellherd/.ssh/authorized_keys' \
        'chmod 600 /home/shellherd/.ssh/authorized_keys' \
        'exec /usr/sbin/sshd -D -e' > /usr/local/bin/spike-entrypoint \
    && chmod 755 /usr/local/bin/spike-entrypoint

EXPOSE 22 60001-60010/udp

CMD ["/usr/local/bin/spike-entrypoint"]
