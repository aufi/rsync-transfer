######################################################################
# Establish a common builder image for all golang-based images
FROM docker.io/golang:1.26 AS golang-builder
USER root
WORKDIR /workspace
# We don't vendor modules. Enforce that behavior
ENV GOFLAGS=-mod=readonly
ENV GO111MODULE=on
ARG TARGETOS
ARG TARGETARCH
ENV GOOS=${TARGETOS:-linux}
ENV GOARCH=${TARGETARCH}

######################################################################
# Build block binary
FROM golang-builder AS blockrsync-builder

# Copy the Go Modules manifests & download dependencies
COPY go.mod go.mod
COPY go.sum go.sum

# Copy the go source
COPY cmd/ cmd/
COPY ./pkg/. pkg/
RUN go mod download

# Build
RUN CGO_ENABLED=0 go build -o blockrsync ./cmd/blockrsync/main.go
RUN CGO_ENABLED=0 go build -o proxy ./cmd/proxy/main.go
RUN CGO_ENABLED=0 go build -o rclone ./cmd/rclone/main.go

######################################################################
# Download the pinned Kopia release and verify its archive before extracting.
FROM golang-builder AS kopia-downloader
RUN set -eu; \
    version=0.23.1; \
    case "${TARGETARCH:-$(dpkg --print-architecture)}" in \
        amd64) arch=x64; sha256=416d0f84a3dbb321a8b2d8f0997b1a0a6e915babe79ee76fa6e4d2bd1e1c5178 ;; \
        arm64) arch=arm64; sha256=a4ffbc019e0b0f932e2632054e73ec521dc1e80172a00095369c53ecf4e5a6cb ;; \
        arm|armhf) arch=arm; sha256=3e0d7fa496941204ae3ff4da52eb2688aff05b43549297109b914b072394ec91 ;; \
        *) printf 'No Kopia release archive for architecture %s\n' "${TARGETARCH:-$(dpkg --print-architecture)}" >&2; exit 1 ;; \
    esac; \
    release="kopia-${version}-linux-${arch}"; \
    curl --fail --silent --show-error --location --retry 3 --output "${release}.tar.gz" \
        "https://github.com/kopia/kopia/releases/download/v${version}/${release}.tar.gz"; \
    printf '%s  %s\n' "$sha256" "${release}.tar.gz" | sha256sum --check; \
    tar -xzf "${release}.tar.gz" "${release}/kopia" "${release}/LICENSE"; \
    install -D -m 0755 "${release}/kopia" /out/kopia; \
    install -m 0644 "${release}/LICENSE" /out/LICENSE

######################################################################
# Final container
FROM registry.access.redhat.com/ubi8/ubi-minimal:latest
RUN microdnf update -y
RUN microdnf -y install openssh-server stunnel rsync nmap ca-certificates findutils gawk && microdnf clean all
COPY sshd_config /etc/ssh/sshd_config
COPY stunnel.conf /etc/stunnel/stunnel.conf
USER 65534:65534

WORKDIR /

##### blockrsync
COPY --from=blockrsync-builder /workspace/blockrsync /blockrsync
COPY --from=blockrsync-builder /workspace/proxy /proxy
COPY --from=blockrsync-builder /workspace/rclone /usr/local/bin/rclone
COPY --from=kopia-downloader /out/kopia /usr/local/bin/kopia
COPY --from=kopia-downloader /out/LICENSE /usr/share/licenses/kopia/LICENSE

# Smoke test — verify binaries are functional
RUN /blockrsync --help && \
    rclone --version && \
    rsync --version && \
    kopia --version
