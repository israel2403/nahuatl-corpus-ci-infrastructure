FROM maven:3.9-eclipse-temurin-21 AS maven
FROM docker:28-cli AS dockercli
FROM jenkins/inbound-agent:jdk21
USER root
COPY --from=maven /usr/share/maven /usr/share/maven
COPY --from=dockercli /usr/local/bin/docker /usr/local/bin/docker
RUN apt-get update && apt-get install -y --no-install-recommends \
    git curl ca-certificates unzip \
    && rm -rf /var/lib/apt/lists/* \
    && ln -s /usr/share/maven/bin/mvn /usr/local/bin/mvn \
    && mkdir -p /home/jenkins/.m2 \
    && chown -R jenkins:jenkins /home/jenkins/.m2
ENV MAVEN_HOME=/usr/share/maven
USER jenkins
