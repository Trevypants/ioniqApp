# Everything that check.sh needs, so that the checks are the same on any computer and on GitHub.
FROM rust:1.100.1-slim-trixie@sha256:ad7ede69a91f2774ba938f9beeb7971568f056854f269b7be7b27cfb4d72062e
ENV LANG=C.UTF-8 QT_QPA_PLATFORM=offscreen QT_QUICK_BACKEND=software PATH=/usr/lib/qt5/bin:/usr/local/cargo/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin
# The cryptography library has some C in it. It is built for the car with the headers of musl.
ENV CC_x86_64_unknown_linux_musl=clang \
    CFLAGS_x86_64_unknown_linux_musl="-nostdlibinc -isystem /usr/include/x86_64-linux-musl"
RUN dpkg --add-architecture amd64 && apt-get update && apt-get install -y --no-install-recommends \
        binutils-multiarch busybox-static ca-certificates clang curl git kcov musl-dev:amd64 openssl procps python3 qemu-user shellcheck unzip xxd zip \
        qtdeclarative5-dev-tools qml-module-qtquick2 qml-module-qttest qml-module-qtquick-window2 \
    && rm -rf /var/lib/apt/lists/*
RUN set -eu; arch=$(uname -m); \
    case "$arch" in \
        x86_64) cov=bbb821cd0a04d712d80a667724b86139373fdf534e51cdbf158ece6d90613267; \
                deny=f035cdae94653ba549241b4ef9e442b35649e9f7f5c1ee462381571763a9ff8c ;; \
        aarch64) cov=b167ba9b715c7d250583b39e7f5c69ede91e68eafe0d40d2b447b13bb4278505; \
                deny=7058ed596d0c395c793f8b9da2a5f9c1701bcf80988bead0e3774b30fc15b68d ;; \
    esac; \
    cd /tmp; \
    curl -fsSLo cov.tgz "https://github.com/taiki-e/cargo-llvm-cov/releases/download/v0.9.4/cargo-llvm-cov-$arch-unknown-linux-musl.tar.gz"; \
    curl -fsSLo deny.tgz "https://github.com/EmbarkStudios/cargo-deny/releases/download/0.22.3/cargo-deny-0.22.3-$arch-unknown-linux-musl.tar.gz"; \
    echo "$cov  cov.tgz" | sha256sum -c; echo "$deny  deny.tgz" | sha256sum -c; \
    tar -xzf cov.tgz -C /usr/local/bin cargo-llvm-cov; \
    tar -xzf deny.tgz -C /usr/local/bin --strip-components=1 --wildcards '*/cargo-deny'; \
    rm cov.tgz deny.tgz
RUN rustup component add clippy rustfmt llvm-tools && rustup target add x86_64-unknown-linux-musl
