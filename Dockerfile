# kubesleep in a container: bash, kubectl, git, ssh, tar. Run it with your kubeconfig mounted:
#   docker run --rm -it -v ~/.kube:/home/kubesleep/.kube:ro -v kubesleep:/var/lib/kubesleep \
#     ghcr.io/aice09/kubesleep:latest shop --shutdown --dry-run
FROM alpine:3.25

ARG KUBECTL_VERSION=v1.37.4
# pinned here, not fetched next to the binary, so a changed download fails the build
ARG KUBECTL_SHA256_amd64=dbb78632a3ce9f64c5dbe98bf4200d3063ef67f806745cdf95caf0e1497f4ca8
ARG KUBECTL_SHA256_arm64=266da77a984d697e61062c7e37ddfee81b95804913ea7e564a9188a04784d871
ARG TARGETARCH=amd64

RUN apk add --no-cache bash coreutils git openssh-client tar gzip ca-certificates curl \
 && curl -fsSLo /usr/local/bin/kubectl "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/${TARGETARCH}/kubectl" \
 && sum=$(eval echo "\$KUBECTL_SHA256_${TARGETARCH}") && [ -n "$sum" ] \
 && echo "$sum  /usr/local/bin/kubectl" | sha256sum -c - \
 && chmod 755 /usr/local/bin/kubectl \
 && apk del curl \
 && adduser -D -u 1000 -h /home/kubesleep kubesleep \
 && install -d -o kubesleep -g kubesleep -m 755 /var/lib/kubesleep

COPY --chmod=755 kubesleep.sh /usr/local/bin/kubesleep

USER 1000:1000
ENV KUBESLEEP_DIR=/var/lib/kubesleep
VOLUME /var/lib/kubesleep
WORKDIR /home/kubesleep
# a run-once CLI, not a service: nothing to health-check
HEALTHCHECK NONE
ENTRYPOINT ["kubesleep"]
CMD ["--help"]
