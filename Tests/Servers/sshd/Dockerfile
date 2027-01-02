# SSH test server for OwnTerm's integration tests. Not for any other use:
# it has a fixed test account and accepts password logins.
ARG BASE_IMAGE=ubuntu:24.04
FROM ${BASE_IMAGE}

# Set to 0 for the server that must have no tmux. With tmux come the full-screen programs
# that the reattach tests run in it.
ARG INSTALL_TMUX=1

RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends openssh-server \
 && if [ "$INSTALL_TMUX" = "1" ]; then \
      DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends tmux vim-tiny htop; \
    fi \
 && rm -rf /var/lib/apt/lists/* /etc/ssh/ssh_host_*_key* \
 && mkdir -p /run/sshd

RUN useradd --create-home --shell /bin/bash ownterm \
 && echo 'ownterm:ownterm-test' | chpasswd

COPY sshd_config /etc/ssh/sshd_config
COPY entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod +x /usr/local/bin/entrypoint.sh

EXPOSE 22
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
