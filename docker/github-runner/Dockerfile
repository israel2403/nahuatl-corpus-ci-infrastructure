FROM docker:28-cli AS dockercli
FROM maven:3.9-eclipse-temurin-21
ARG RUNNER_VERSION
ARG RUNNER_SHA256
USER root
# The Rocky host runs in FIPS mode and its kernel flag is visible in containers.
# Ubuntu OpenSSL then forces FIPS mode without the FIPS module, which breaks
# every OpenSSL call (apt's ca-certificates step fails with "out of memory").
ENV OPENSSL_FORCE_FIPS_MODE=0
RUN apt-get update && apt-get install -y --no-install-recommends \
    git curl ca-certificates unzip tar gzip libicu-dev \
    && rm -rf /var/lib/apt/lists/* \
    && useradd --create-home --uid 1001 --shell /bin/bash runner
COPY --from=dockercli /usr/local/bin/docker /usr/local/bin/docker
WORKDIR /home/runner/actions-runner
RUN test -n "$RUNNER_VERSION" && test -n "$RUNNER_SHA256" \
    && curl -fL --retry 3 \
       "https://github.com/actions/runner/releases/download/v${RUNNER_VERSION}/actions-runner-linux-x64-${RUNNER_VERSION}.tar.gz" \
       -o /tmp/runner.tar.gz \
    && printf '%s  %s\n' "$RUNNER_SHA256" /tmp/runner.tar.gz | sha256sum -c - \
    && tar -xzf /tmp/runner.tar.gz \
    && rm /tmp/runner.tar.gz \
    && ./bin/installdependencies.sh \
    && mkdir -p /home/runner/_work /home/runner/.m2 \
    && chown -R runner:runner /home/runner
COPY --chmod=0755 entrypoint.sh /usr/local/bin/runner-entrypoint
USER runner
ENTRYPOINT ["/usr/local/bin/runner-entrypoint"]
