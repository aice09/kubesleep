# kubesleep in a container: bash, kubectl, git, ssh, tar. Run it with your kubeconfig mounted:
#   docker run --rm -it -v ~/.kube:/home/kubesleep/.kube:ro -v kubesleep:/var/lib/kubesleep \
#     ghcr.io/aice09/kubesleep:latest shop --shutdown --dry-run
FROM alpine:3.25

ARG KUBECTL_VERSION=v1.37.4
ARG TARGETARCH=amd64

RUN apk add --no-cache bash coreutils git openssh-client tar gzip ca-certificates curl \
 && curl -fsSLo /usr/local/bin/kubectl "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/${TARGETARCH}/kubectl" \
 && curl -fsSLo /tmp/kubectl.sha256 "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/${TARGETARCH}/kubectl.sha256" \
 && echo "$(cat /tmp/kubectl.sha256)  /usr/local/bin/kubectl" | sha256sum -c - \
 && chmod 755 /usr/local/bin/kubectl && rm /tmp/kubectl.sha256 \
 && apk del curl \
 && adduser -D -u 1000 -h /home/kubesleep kubesleep \
 && install -d -o kubesleep -g kubesleep -m 755 /var/lib/kubesleep

COPY --chmod=755 kubesleep.sh /usr/local/bin/kubesleep

USER 1000:1000
ENV KUBESLEEP_DIR=/var/lib/kubesleep
VOLUME /var/lib/kubesleep
WORKDIR /home/kubesleep
ENTRYPOINT ["kubesleep"]
CMD ["--help"]
